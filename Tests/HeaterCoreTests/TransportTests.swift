import Darwin
import Foundation
import XCTest
@testable import HeaterCore

final class TransportTests: XCTestCase, @unchecked Sendable {
    func testActualUDPReadAndConfirmedControl() async throws {
        let server = try FakeHeater()
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", port: server.port)
        let initial = try await client.read()
        XCTAssertEqual(initial.temperature, 21.3)
        XCTAssertEqual(initial.mode, .auto)
        let result = try await client.set(.temperature(23))
        XCTAssertEqual(result.target, 23)
        let controls = server.controls
        XCTAssertEqual(controls.count, 1)
        XCTAssertEqual(controls.first?["D0310E"] as? Int, 23)
        XCTAssertNil(controls.first?["D03102"])
    }

    func testChangedIdentityBlocksControlBeforeWrite() async throws {
        let server = try FakeHeater()
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", deviceID: "previous-device", port: server.port)
        do {
            _ = try await client.set(.power(true))
            XCTFail("Changed identity must not be controlled")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("different heater"))
        }
        XCTAssertTrue(server.controls.isEmpty)
    }

    func testSuccessfulAckWithoutReadbackIsNotSuccess() async throws {
        let server = try FakeHeater(applyControls: false)
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", port: server.port)
        do {
            _ = try await client.set(.temperature(25))
            XCTFail("An acknowledgement must not replace confirmed state")
        } catch HeaterError.unconfirmed {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testNativeTimerSetCancelAndNoOpUseConfirmedReadback() async throws {
        let server = try FakeHeater()
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", port: server.port)
        let clear = try await client.set(.timer(hours: 0))
        XCTAssertEqual(clear.timer, 0)
        XCTAssertTrue(server.controls.isEmpty)
        let armed = try await client.set(.timer(hours: 2))
        XCTAssertEqual(armed.timer, 3)
        XCTAssertEqual(armed.timerRemainingMinutes, 120)
        let cancelled = try await client.set(.timer(hours: 0))
        XCTAssertEqual(cancelled.timerRemainingMinutes, 0)
        XCTAssertTrue(cancelled.isOn)
        XCTAssertEqual(server.controls.count, 2)
        XCTAssertTrue(server.controls.allSatisfy { $0["D03102"] == nil && $0["D0310C"] == nil })
    }

    func testTimerRejectsFreshOffUnsupportedAndExpiringStatesBeforeWrite() async throws {
        for fields: [String: Any] in [
            ["D03102": 0], ["D03110": NSNull()], ["D03211": NSNull()],
            ["D03110": 2, "D03211": 1],
        ] {
            let server = try FakeHeater(overrides: fields)
            server.start()
            let client = HeaterClient(host: "127.0.0.1", port: server.port)
            do { _ = try await client.set(.timer(hours: 1)); XCTFail("Unsafe timer write") }
            catch HeaterError.timerUncertain { XCTFail("A rejected preflight is not an attempted timer write") }
            catch {}
            XCTAssertTrue(server.controls.isEmpty)
            server.stop()
        }
    }

    func testTimerAcknowledgementWithoutAppliedStateIsUnconfirmedAndNotReplayed() async throws {
        let server = try FakeHeater(applyControls: false)
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", port: server.port)
        do { _ = try await client.set(.timer(hours: 1)); XCTFail("Unconfirmed timer") }
        catch HeaterError.timerUncertain(let reason) { XCTAssertTrue(reason.contains("Philips Air+")) }
        catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(server.controls.count, 1)
    }

    func testTimerPowerChangeIsUncertainAndDoesNotTriggerCleanupWrites() async throws {
        let server = try FakeHeater(powerOffAfterTimer: true)
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", port: server.port)
        do { _ = try await client.set(.timer(hours: 1)); XCTFail("Power changed during timer write") }
        catch HeaterError.timerUncertain(let reason) { XCTAssertTrue(reason.contains("Power changed")) }
        catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(server.controls.count, 1)
        XCTAssertNil(server.controls.first?["D03102"])
    }

    func testMalformedAndUnknownTimerAcknowledgementsAreUncertainWithoutReplay() async throws {
        for acknowledgement in ["not json", "{}", "{\"status\":\"unknown\"}", "{\"status\":\"failed\"}"] {
            let server = try FakeHeater(acknowledgement: acknowledgement)
            server.start()
            let client = HeaterClient(host: "127.0.0.1", port: server.port)
            do { _ = try await client.set(.timer(hours: 1)); XCTFail("Unknown timer outcome") }
            catch HeaterError.timerUncertain {} catch { XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(server.controls.count, 1)
            server.stop()
        }
    }

    func testExplicitTimerRejectionRemainsANormalError() async throws {
        let server = try FakeHeater(applyControls: false, controlResponseCode: 128)
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", port: server.port)
        do { _ = try await client.set(.timer(hours: 1)); XCTFail("Rejected timer") }
        catch HeaterError.rejected {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(server.controls.count, 1)
    }

    func testTimedOutTimerWriteIsUncertainAndNeverReplayed() async throws {
        let server = try FakeHeater(acknowledgement: nil)
        server.start()
        defer { server.stop() }
        let client = HeaterClient(host: "127.0.0.1", port: server.port)
        do { _ = try await client.set(.timer(hours: 1)); XCTFail("Unanswered timer write") }
        catch HeaterError.timerUncertain {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(server.controls.count, 1)
    }
}

private final class FakeHeater: @unchecked Sendable {
    let port: UInt16
    private let socket: UDPSocket
    private let lock = NSLock()
    private var running = true
    private var received = [[String: Any]]()
    private let applyControls: Bool
    private let stopped = DispatchSemaphore(value: 0)
    private let overrides: [String: Any]
    private let powerOffAfterTimer: Bool
    private let acknowledgement: String?
    private let controlResponseCode: UInt8

    var controls: [[String: Any]] { lock.withLock { received } }

    init(applyControls: Bool = true, overrides: [String: Any] = [:], powerOffAfterTimer: Bool = false,
         acknowledgement: String? = "{\"status\":\"success\"}", controlResponseCode: UInt8 = 69) throws {
        let udp = try UDPSocket()
        socket = udp
        self.applyControls = applyControls
        self.overrides = overrides
        self.powerOffAfterTimer = powerOffAfterTimer
        self.acknowledgement = acknowledgement
        self.controlResponseCode = controlResponseCode
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(udp.descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw HeaterError.network("Cannot bind test socket") }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(udp.descriptor, $0, &size) }
        }
        port = UInt16(bigEndian: address.sin_port)
    }

    func start() {
        Thread { [self] in
            defer { stopped.signal() }
            var state: [String: Any] = ["D01S05": "CX3120/01", "DeviceId": "simulated-heater", "D03102": 1,
                                       "D0310C": 0, "D0310E": 22, "D03224": 213, "D0320F": 0,
                                       "D03110": 0, "D03211": 0]
            overrides.forEach { state[$0.key] = $0.value }
            var cipher = PhilipsCipher(counter: 1)
            while lock.withLock({ running }) {
                do {
                    let (data, host, port) = try socket.receive(timeout: 0.1)
                    let request = try CoAPMessage.decode(data)
                    let payload: Data
                    var responseCode: UInt8 = 69
                    if request.code == 1 {
                        let json = try JSONSerialization.data(withJSONObject: ["state": ["reported": state]])
                        payload = Data(try cipher.encrypt(json).utf8)
                    } else if request.payload.count == 8 {
                        payload = Data("00000001".utf8)
                    } else {
                        let clear = try PhilipsCipher.decrypt(String(decoding: request.payload, as: UTF8.self))
                        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: clear) as? [String: Any])
                        let desired = try XCTUnwrap((root["state"] as? [String: Any])?["desired"] as? [String: Any])
                        lock.withLock { received.append(desired) }
                        if applyControls {
                            desired.filter { $0.key.hasPrefix("D03") }.forEach { state[$0.key] = $0.value }
                            if let timer = desired["D03110"] as? Int {
                                state["D03211"] = timer == 0 ? 0 : (timer - 1) * 60
                                if powerOffAfterTimer { state["D03102"] = 0 }
                            }
                        }
                        guard let acknowledgement else { continue }
                        payload = Data(acknowledgement.utf8)
                        responseCode = controlResponseCode
                    }
                    let response = CoAPMessage(code: responseCode, token: request.token, payload: payload)
                    try socket.send(response.encoded(path: []), host: host, port: port)
                } catch HeaterError.timeout { continue }
                catch { XCTFail("Fake heater: \(error)"); return }
            }
        }.start()
    }

    func stop() {
        lock.withLock { running = false }
        _ = stopped.wait(timeout: .now() + 2)
    }
}
