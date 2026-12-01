import Darwin
import CoreFoundation
import Foundation

public enum HeaterMode: Int, CaseIterable, Identifiable, Sendable {
    case auto = 0, high = 65, low = 66, medium = 67, fan = -127
    public var id: Int { rawValue }
    public var title: String {
        switch self {
        case .auto: "Auto"
        case .low: "Low · 900 W"
        case .medium: "Medium · 1200 W"
        case .high: "High · 2000 W"
        case .fan: "Fan"
        }
    }
    public static var allCases: [Self] { [.auto, .low, .medium, .high, .fan] }
}

public struct HeaterSnapshot: Sendable, Codable {
    public let model: String
    public let deviceID: String
    public let name: String
    public let firmware: String?
    public let isOn: Bool
    public let mode: HeaterMode?
    public let target: Int?
    public let temperature: Double?
    public let oscillating: Bool?
    public let heating: Int?
    public let timer: Int?
    public let timerRemainingMinutes: Int?

    init(reported: [String: Any]) throws {
        guard let model = reported["D01S05"] as? String,
              model.split(separator: "/").first == "CX3120",
              let id = reported["DeviceId"] as? String, !id.isEmpty else {
            throw HeaterError.invalid("A different device responded, or the CX3120 model could not be verified.")
        }
        func integer(_ key: String) -> Int? {
            if let number = reported[key] as? NSNumber { return Int(exactly: number.doubleValue) }
            if let string = reported[key] as? String { return Int(string) }
            return nil
        }
        guard let power = integer("D03102"), [0, 1].contains(power) else {
            throw HeaterError.invalid("The heater did not report its power state.")
        }
        self.model = model
        deviceID = id
        name = reported["D01S03"] as? String ?? "Philips CX3120"
        firmware = reported["D01S12"] as? String
        isOn = power == 1
        mode = integer("D0310C").flatMap(HeaterMode.init(rawValue:))
        target = integer("D0310E").flatMap { (1...37).contains($0) ? $0 : nil }
        temperature = integer("D03224").flatMap { (-500...1_000).contains($0) ? Double($0) / 10 : nil }
        oscillating = integer("D0320F").flatMap { [0, 45].contains($0) ? $0 == 45 : nil }
        heating = integer("D0313F")
        func timerInteger(_ key: String, range: ClosedRange<Int>) -> Int? {
            if let number = reported[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return integer(key).flatMap { range.contains($0) ? $0 : nil }
        }
        timer = timerInteger("D03110", range: 0...13)
        timerRemainingMinutes = timerInteger("D03211", range: 0...720)
    }

    public var activity: String {
        if !isOn { return "Off" }
        switch heating {
        case 65, 66, 67: return "Heating"
        case -16: return "At target"
        case 0: return "Fan"
        default: return "On"
        }
    }
}

extension HeaterMode: Codable {}

public enum HeaterCommand: Sendable {
    case power(Bool), mode(HeaterMode), temperature(Int), oscillation(Bool), timer(hours: Int)

    func values() throws -> [String: Int] {
        switch self {
        case .power(let enabled): return ["D03102": enabled ? 1 : 0]
        case .mode(let mode): return ["D0310C": mode.rawValue]
        case .temperature(let value):
            guard (1...37).contains(value) else { throw HeaterError.invalid("Temperature must be between 1 and 37 °C.") }
            return ["D0310E": value]
        case .oscillation(let enabled): return ["D0320F": enabled ? 45 : 0]
        case .timer(let hours):
            guard (0...12).contains(hours) else { throw HeaterError.invalid("Off timer must be between 1 and 12 hours, or cancelled.") }
            return ["D03110": hours == 0 ? 0 : hours + 1]
        }
    }

    func matches(_ state: HeaterSnapshot) -> Bool {
        switch self {
        case .power(let value): return state.isOn == value
        case .mode(let value): return state.mode == value
        case .temperature(let value): return state.target == value
        case .oscillation(let value): return state.oscillating == value
        case .timer(let hours):
            guard (0...12).contains(hours), state.isOn, let remaining = state.timerRemainingMinutes else { return false }
            if hours == 0 { return state.timer == 0 && remaining == 0 }
            return state.timer == hours + 1 && ((hours * 60 - 1)...(hours * 60)).contains(remaining)
        }
    }
}

public actor HeaterClient {
    public let host: String
    private let port: UInt16
    private var deviceID: String?

    public init(host: String, deviceID: String? = nil, port: UInt16 = 5683) {
        self.host = host
        self.deviceID = deviceID
        self.port = port
    }

    public func read() throws -> HeaterSnapshot {
        let session = try CoAPSession(host: host, port: port)
        _ = try synchronize(session)
        return try read(session)
    }

    public func set(_ command: HeaterCommand) throws -> HeaterSnapshot {
        let values = try command.values()
        let session = try CoAPSession(host: host, port: port)
        var cipher = try synchronize(session)
        let before = try read(session)
        if case .temperature = command, before.mode != .auto {
            throw HeaterError.invalid("Target temperature is available in Auto mode.")
        }
        if case .timer(let hours) = command {
            guard before.isOn else { throw HeaterError.invalid("Off timer requires the heater to be on. A timer set while off can turn it on later.") }
            guard let timer = before.timer, let remaining = before.timerRemainingMinutes,
                  timer != 0 || remaining == 0 else { throw HeaterError.invalid("The heater did not report a supported timer state.") }
            if timer > 0 && remaining <= 1 {
                throw HeaterError.invalid("The current timer is about to expire. Wait for the heater's next state before changing it.")
            }
            if hours == 0 && timer == 0 { return before }
        }
        var desired: [String: Any] = ["CommandType": "app", "DeviceId": "", "EnduserId": ""]
        values.forEach { desired[$0.key] = $0.value }
        let json = try JSONSerialization.data(withJSONObject: ["state": ["desired": desired]], options: [.sortedKeys])
        let payload = Data(try cipher.encrypt(json).utf8)
        var receivedControlResponse = false
        do {
            let response = try session.exchange(code: 2, path: "control", payload: payload)
            receivedControlResponse = true
            guard let ack = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                  ack["status"] as? String == "success" else { throw HeaterError.rejected }
            for _ in 0..<3 {
                let after = try read(session)
                if case .timer = command, !after.isOn {
                    throw HeaterError.timerUncertain("Power changed during the timer request. Its action is uncertain; check the device timer in Philips Air+.")
                }
                if command.matches(after) { return after }
                Thread.sleep(forTimeInterval: 0.25)
            }
            throw HeaterError.unconfirmed
        } catch {
            if case .timer = command {
                if !receivedControlResponse, case HeaterError.rejected = error { throw error }
                if case HeaterError.timerUncertain = error { throw error }
                throw HeaterError.timerUncertain("The timer request may have been applied. Check the device timer in Philips Air+ before trying again.")
            }
            throw error
        }
    }

    private func synchronize(_ session: CoAPSession) throws -> PhilipsCipher {
        let nonce = String(format: "%08X", UInt32.random(in: .min ... .max))
        let response = try session.exchange(code: 2, path: "sync", payload: Data(nonce.utf8))
        guard let key = String(data: response, encoding: .ascii), key.count == 8,
              let counter = UInt32(key, radix: 16) else { throw HeaterError.invalid("Invalid synchronization response.") }
        return PhilipsCipher(counter: counter)
    }

    private func read(_ session: CoAPSession) throws -> HeaterSnapshot {
        let response = try session.exchange(code: 1, path: "status", observe: true)
        guard let envelope = String(data: response, encoding: .ascii) else { throw HeaterError.invalid("Invalid response encoding.") }
        let json = try PhilipsCipher.decrypt(envelope)
        guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let state = root["state"] as? [String: Any], let reported = state["reported"] as? [String: Any] else {
            throw HeaterError.invalid("The response does not contain the heater state.")
        }
        let snapshot = try HeaterSnapshot(reported: reported)
        if let deviceID, deviceID != snapshot.deviceID {
            throw HeaterError.invalid("A different heater is using this IP address. Check your heater's address.")
        }
        deviceID = snapshot.deviceID
        return snapshot
    }
}

public struct DiscoveredHeater: Sendable {
    public let host: String
    public let state: HeaterSnapshot
}

public enum HeaterDiscovery {
    public static func find() async throws -> [DiscoveredHeater] {
        try await Task.detached(priority: .utility) {
            let socket = try UDPSocket()
            let token = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
            let nonce = String(format: "%08X", UInt32.random(in: .min ... .max))
            let request = CoAPMessage(code: 2, token: token, payload: Data(nonce.utf8))
                .encoded(path: ["sys", "dev", "sync"])
            for host in localHosts() { try? socket.send(request, host: host, port: 5683) }
            var responders = Set<String>()
            let deadline = Date().addingTimeInterval(4)
            while Date() < deadline {
                do {
                    let (data, host, port) = try socket.receive(timeout: deadline.timeIntervalSinceNow)
                    if port == 5683, let message = try? CoAPMessage.decode(data), message.token == token,
                       message.code >> 5 == 2 { responders.insert(host) }
                } catch HeaterError.timeout { break }
            }
            var devices = [DiscoveredHeater]()
            for host in responders.sorted() {
                if let snapshot = try? await HeaterClient(host: host).read() {
                    devices.append(DiscoveredHeater(host: host, state: snapshot))
                }
            }
            return devices
        }.value
    }

    // shortcut: discovery covers physical IPv4 LANs up to /24; use manual IP for larger or routed networks.
    private static func localHosts() -> Set<String> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var cursor = first
        var hosts = Set<String>()
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let info = current.pointee
            guard let address = info.ifa_addr, let mask = info.ifa_netmask,
                  address.pointee.sa_family == AF_INET, String(cString: info.ifa_name).hasPrefix("en"),
                  info.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr.bigEndian
            let netmask = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr.bigEndian
            let count = ~netmask
            guard count >= 3, count <= 255 else { continue }
            let network = ip & netmask
            for offset in 1..<count where network + offset != ip {
                let value = network + offset
                hosts.insert("\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)")
            }
        }
        return hosts
    }
}
