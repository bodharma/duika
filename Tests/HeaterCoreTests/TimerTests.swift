import Foundation
import XCTest
@testable import HeaterCore

final class TimerTests: XCTestCase {
    private func state(timer: Any = 0, remaining: Any = 0) throws -> HeaterSnapshot {
        try HeaterSnapshot(reported: ["D01S05": "CX3120/01", "DeviceId": "synthetic-unit",
            "D03102": 1, "D03110": timer, "D03211": remaining])
    }

    func testTimerFieldsAreOptionalStrictBoundedIntegers() throws {
        XCTAssertEqual(try state(timer: "2", remaining: 59).timer, 2)
        XCTAssertEqual(try state(timer: 2, remaining: "59").timerRemainingMinutes, 59)
        for invalid: Any in [NSNull(), true, 1.5, -1, 14, "bad"] {
            XCTAssertNil(try state(timer: invalid).timer)
        }
        for invalid: Any in [NSNull(), false, 1.5, -1, 721, "bad"] {
            XCTAssertNil(try state(remaining: invalid).timerRemainingMinutes)
        }
        XCTAssertEqual(try state(timer: 1, remaining: 30).timer, 1)
    }

    func testTimerHoursUseDocumentedCodesWithoutPowerChanges() throws {
        XCTAssertEqual(try HeaterCommand.timer(hours: 0).values(), ["D03110": 0])
        for hours in 1...12 {
            XCTAssertEqual(try HeaterCommand.timer(hours: hours).values(), ["D03110": hours + 1])
        }
        for hours in [-1, 13, Int.max] { XCTAssertThrowsError(try HeaterCommand.timer(hours: hours).values()) }
    }

    func testConfirmationNeedsCodeAndRemainingMinutes() throws {
        XCTAssertTrue(HeaterCommand.timer(hours: 1).matches(try state(timer: 2, remaining: 60)))
        XCTAssertTrue(HeaterCommand.timer(hours: 1).matches(try state(timer: 2, remaining: 59)))
        XCTAssertFalse(HeaterCommand.timer(hours: 1).matches(try state(timer: 2, remaining: 30)))
        XCTAssertFalse(HeaterCommand.timer(hours: 1).matches(try state(timer: 2, remaining: 0)))
        XCTAssertFalse(HeaterCommand.timer(hours: 0).matches(try state(timer: 0, remaining: 1)))
        XCTAssertTrue(HeaterCommand.timer(hours: 0).matches(try state(timer: 0, remaining: 0)))
    }
}
