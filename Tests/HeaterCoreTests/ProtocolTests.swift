import Foundation
import XCTest
@testable import HeaterCore

final class ProtocolTests: XCTestCase {
    func testIndependentEncryptionVector() throws {
        var cipher = PhilipsCipher(counter: 1)
        let encrypted = try cipher.encrypt(Data("hello".utf8))
        XCTAssertEqual(encrypted, "000000027AB085995C0C54C5BF2A6460817229EB54B79948D7BD606BA45CC5E685091C5C98609DFC96AC1833D351775B925F7BFF")
        XCTAssertEqual(String(encrypted.prefix(8)), "00000002")
        XCTAssertEqual(try PhilipsCipher.decrypt(encrypted), Data("hello".utf8))
    }

    func testRejectsTamperingAndMalformedEnvelopes() throws {
        var cipher = PhilipsCipher(counter: .max)
        let encrypted = try cipher.encrypt(Data("test".utf8))
        XCTAssertTrue(encrypted.hasPrefix("00000000"))
        XCTAssertThrowsError(try PhilipsCipher.decrypt(String(encrypted.dropLast()) + "Z"))
        for input in ["", "00", String(repeating: "0", count: 72), String(repeating: "Z", count: 104)] {
            XCTAssertThrowsError(try PhilipsCipher.decrypt(input))
        }
    }

    func testCoAPOptionsAndTruncation() throws {
        let packet = CoAPMessage(code: 69, token: [1, 2, 3, 4], payload: Data("ok".utf8))
        let wire = packet.encoded(path: ["sys", "dev", "status"], observe: 0)
        let decoded = try CoAPMessage.decode(wire)
        XCTAssertEqual(decoded.token, packet.token)
        XCTAssertEqual(decoded.payload, packet.payload)
        XCTAssertEqual(decoded.code, 69)
        for bytes: [UInt8] in [[], [0x54, 69, 0, 1], [0x54, 69, 0, 1, 1, 2, 3, 4, 0xDD],
                                [0x54, 69, 0, 1, 1, 2, 3, 4, 0xFF]] {
            XCTAssertThrowsError(try CoAPMessage.decode(Data(bytes)))
        }
    }

    func testSnapshotDoesNotInventMissingValues() throws {
        let state = try HeaterSnapshot(reported: ["D01S05": "CX3120/01", "DeviceId": "unit-1",
            "D03102": 0, "D03224": 213, "D0310C": 67, "D0320F": 45])
        XCTAssertEqual(state.temperature, 21.3)
        XCTAssertEqual(state.mode, .medium)
        XCTAssertFalse(state.isOn)
        XCTAssertTrue(state.oscillating == true)
        XCTAssertNil(state.target)
        XCTAssertThrowsError(try HeaterSnapshot(reported: ["D01S05": "AC0850", "DeviceId": "x", "D03102": 1]))
        XCTAssertThrowsError(try HeaterSnapshot(reported: ["D01S05": "CX3120/01", "D03102": 1]))
        XCTAssertThrowsError(try HeaterSnapshot(reported: ["D01S05": "CX3120/01", "DeviceId": "x"]))
        XCTAssertThrowsError(try HeaterSnapshot(reported: ["D01S05": "CX3120/01", "DeviceId": "x", "D03102": 1.5]))
    }

    func testCommandsValidateRangeAndKeepPowerExplicit() throws {
        XCTAssertEqual(try HeaterCommand.temperature(22).values(), ["D0310E": 22])
        XCTAssertEqual(try HeaterCommand.mode(.fan).values(), ["D0310C": -127])
        XCTAssertEqual(try HeaterCommand.oscillation(true).values(), ["D0320F": 45])
        XCTAssertEqual(try HeaterCommand.power(false).values(), ["D03102": 0])
        XCTAssertThrowsError(try HeaterCommand.temperature(0).values())
        XCTAssertThrowsError(try HeaterCommand.temperature(38).values())
    }

    func testHostValidation() {
        for host in ["", "https://192.168.1.2", "127.0.0.1;echo", "999.1.1.1", "224.0.0.1", "255.255.255.255", "0.0.0.0"] {
            XCTAssertFalse(UDPSocket.validHost(host), host)
        }
        XCTAssertTrue(UDPSocket.validHost("192.168.1.20"))
    }
}
