import Darwin
import Foundation

struct CoAPMessage {
    var code: UInt8
    var token: [UInt8]
    var payload: Data = Data()
    var messageID: UInt16 = .random(in: .min ... .max)
    var type: UInt8 = 1

    func encoded(path: [String], observe: UInt8? = nil) -> Data {
        var bytes: [UInt8] = [0x40 | (type << 4) | UInt8(token.count), code,
                              UInt8(messageID >> 8), UInt8(messageID & 255)] + token
        var previous = 0
        if let observe {
            bytes += observe == 0 ? [0x60] : [0x61, observe]
            previous = 6
        }
        for part in path {
            let value = Array(part.utf8)
            precondition(value.count < 13)
            bytes.append(UInt8((11 - previous) << 4 | value.count))
            bytes += value
            previous = 11
        }
        if !payload.isEmpty { bytes += [0xFF] + payload }
        return Data(bytes)
    }

    static func decode(_ data: Data) throws -> Self {
        let bytes = Array(data)
        guard bytes.count >= 4, bytes[0] >> 6 == 1 else { throw malformed() }
        let length = Int(bytes[0] & 15)
        guard length <= 8, bytes.count >= 4 + length else { throw malformed() }
        var index = 4 + length
        func extended(_ nibble: Int) throws -> Int {
            switch nibble {
            case 0...12: return nibble
            case 13:
                guard index < bytes.count else { throw malformed() }
                defer { index += 1 }
                return 13 + Int(bytes[index])
            case 14:
                guard index + 1 < bytes.count else { throw malformed() }
                defer { index += 2 }
                return 269 + Int(bytes[index]) * 256 + Int(bytes[index + 1])
            default: throw malformed()
            }
        }
        while index < bytes.count, bytes[index] != 0xFF {
            let header = bytes[index]
            index += 1
            _ = try extended(Int(header >> 4))
            let count = try extended(Int(header & 15))
            guard count <= bytes.count - index else { throw malformed() }
            index += count
        }
        var payload = Data()
        if index < bytes.count {
            guard index + 1 < bytes.count else { throw malformed() }
            payload = Data(bytes[(index + 1)...])
        }
        return Self(code: bytes[1], token: Array(bytes[4..<4 + length]), payload: payload,
                    messageID: UInt16(bytes[2]) << 8 | UInt16(bytes[3]), type: (bytes[0] >> 4) & 3)
    }

    private static func malformed() -> HeaterError { .invalid("Invalid CoAP response.") }
}

final class UDPSocket {
    let descriptor: Int32

    init() throws {
        descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw HeaterError.network(String(cString: strerror(errno))) }
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
    }

    deinit { close(descriptor) }

    static func validHost(_ host: String) -> Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return false }
        let value = UInt32(bigEndian: address.s_addr)
        return value != 0 && value >> 24 != 0 && value >> 24 < 224 && value != UInt32.max
    }

    func send(_ data: Data, host: String, port: UInt16) throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw HeaterError.invalid("Enter the heater's IPv4 address.") }
        let sent = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                data.withUnsafeBytes { sendto(descriptor, $0.baseAddress, data.count, 0, destination, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard sent == data.count else { throw HeaterError.network(String(cString: strerror(errno))) }
    }

    func receive(timeout: TimeInterval) throws -> (Data, String, UInt16) {
        var item = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let result = poll(&item, 1, Int32(max(0, timeout) * 1_000))
        guard result != 0 else { throw HeaterError.timeout }
        guard result > 0 else { throw HeaterError.network(String(cString: strerror(errno))) }
        var source = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bytes = [UInt8](repeating: 0, count: 65_535)
        let count = withUnsafeMutablePointer(to: &source) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(descriptor, &bytes, bytes.count, 0, $0, &size)
            }
        }
        guard count >= 0 else { throw HeaterError.network(String(cString: strerror(errno))) }
        var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &source.sin_addr, &ip, socklen_t(ip.count)) != nil else {
            throw HeaterError.network("Could not read the response address.")
        }
        let host = String(decoding: ip.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return (Data(bytes.prefix(count)), host, UInt16(bigEndian: source.sin_port))
    }
}

final class CoAPSession {
    let host: String
    let port: UInt16
    let socket: UDPSocket

    init(host: String, port: UInt16 = 5683) throws {
        guard UDPSocket.validHost(host) else { throw HeaterError.invalid("Enter the heater's IPv4 address.") }
        self.host = host
        self.port = port
        socket = try UDPSocket()
    }

    func exchange(code: UInt8, path: String, payload: Data = Data(), observe: Bool = false) throws -> Data {
        let token = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        let message = CoAPMessage(code: code, token: token, payload: payload)
        let parts = ["sys", "dev", path]
        try socket.send(message.encoded(path: parts, observe: observe ? 0 : nil), host: host, port: port)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let (data, sender, senderPort) = try socket.receive(timeout: deadline.timeIntervalSinceNow)
            guard sender == host, senderPort == port else { continue }
            let response = try CoAPMessage.decode(data)
            guard response.token == token else { continue }
            if response.type == 0 {
                let ack = CoAPMessage(code: 0, token: [], messageID: response.messageID, type: 2)
                try socket.send(ack.encoded(path: []), host: host, port: port)
            }
            guard response.code >> 5 == 2 else { throw HeaterError.rejected }
            if observe {
                let cancel = CoAPMessage(code: 1, token: token)
                try socket.send(cancel.encoded(path: parts, observe: 1), host: host, port: port)
            }
            return response.payload
        }
        throw HeaterError.timeout
    }
}
