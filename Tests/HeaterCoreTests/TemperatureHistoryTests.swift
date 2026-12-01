import Foundation
import XCTest
@testable import HeaterCore

final class TemperatureHistoryTests: XCTestCase {
    private func databaseURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("private/history.sqlite3")
    }

    private func reading(_ time: TimeInterval, device: String = "sample-unit", room: Double? = 20,
                         target: Double? = 22, heating: Int? = 1, mode: HeaterMode? = .auto,
                         isOn: Bool = true) -> RoomReading {
        RoomReading(date: Date(timeIntervalSince1970: time), deviceID: device, room: room,
                    target: target, heating: heating, mode: mode, isOn: isOn)
    }

    func testPersistsSamplesInInclusiveRangeAndKeepsDevicesSeparate() throws {
        let url = try databaseURL()
        let history = try TemperatureHistory(url: url)
        for time in [30.0, 10, 20, 40] { try history.record(reading(time)) }
        try history.record(reading(20, device: "other-unit", room: 99))
        let reopened = try TemperatureHistory(url: url)
        let samples = try reopened.room(deviceID: "sample-unit", since: Date(timeIntervalSince1970: 10),
                                        until: Date(timeIntervalSince1970: 30))
        XCTAssertEqual(samples.map { $0.date.timeIntervalSince1970 }, [10, 20, 30])
        XCTAssertEqual(samples.map(\.room), [20, 20, 20])
        XCTAssertEqual(samples.map(\.target), [22, 22, 22])
        XCTAssertEqual(samples.map(\.heating), [1, 1, 1])
        XCTAssertTrue(samples.allSatisfy { $0.isOn && $0.mode == .auto })
        XCTAssertEqual(try reopened.room(deviceID: "other-unit", since: .distantPast, until: .distantFuture).count, 1)
    }

    func testPreservesMissingMeasurementsWithoutInventingValues() throws {
        let history = try TemperatureHistory(url: databaseURL())
        try history.record(reading(10, room: nil, target: nil, heating: nil, mode: nil, isOn: false))
        try history.record(reading(20, room: 19, mode: .fan))
        let samples = try history.room(deviceID: "sample-unit", since: .distantPast, until: .distantFuture)
        XCTAssertEqual(samples.count, 2)
        guard samples.count == 2 else { return }
        XCTAssertNil(samples[0].room)
        XCTAssertNil(samples[0].target)
        XCTAssertNil(samples[0].mode)
        XCTAssertNil(samples[0].heating)
        XCTAssertFalse(samples[0].isOn)
        XCTAssertEqual(samples[1].room, 19)
        XCTAssertEqual(samples[1].mode, .fan)
        XCTAssertEqual(samples[1].target, 22)
    }

    func testDuplicateTimeReplacesOnlyTheMatchingDeviceOrCity() throws {
        let history = try TemperatureHistory(url: databaseURL())
        try history.record(reading(10, room: 18))
        try history.record(reading(10, device: "other-unit", room: 30))
        try history.record(reading(10, room: 19))
        XCTAssertEqual(try history.room(deviceID: "sample-unit", since: .distantPast, until: .distantFuture).map(\.room), [19])
        XCTAssertEqual(try history.room(deviceID: "other-unit", since: .distantPast, until: .distantFuture).map(\.room), [30])
        for (city, value) in [(101, 2.0), (202, 8.0), (101, 3.0)] {
            try history.record(OutdoorReading(date: Date(timeIntervalSince1970: 10), cityID: city, temperature: value))
        }
        XCTAssertEqual(try history.outdoor(cityID: 101, since: .distantPast, until: .distantFuture).map(\.temperature), [3])
        XCTAssertEqual(try history.outdoor(cityID: 202, since: .distantPast, until: .distantFuture).map(\.temperature), [8])
    }

    func testOutdoorHistoryKeepsCitiesSeparateAndDoesNotDeleteOlderData() throws {
        let history = try TemperatureHistory(url: databaseURL())
        for (city, time, value) in [(101, 10.0, -4.5), (202, 10.0, 8.0), (101, 30.0, -2.0)] {
            try history.record(OutdoorReading(date: Date(timeIntervalSince1970: time), cityID: city, temperature: value))
        }
        let samples = try history.outdoor(cityID: 101, since: Date(timeIntervalSince1970: 10), until: Date(timeIntervalSince1970: 30))
        XCTAssertEqual(samples.map(\.temperature), [-4.5, -2])
        XCTAssertEqual(samples.map(\.cityID), [101, 101])
        XCTAssertEqual(try history.outdoor(cityID: 202, since: .distantPast, until: .distantFuture).map(\.temperature), [8])
        XCTAssertEqual(try history.outdoor(cityID: 101, since: .distantPast, until: Date(timeIntervalSince1970: 10)).count, 1)
    }

    func testRejectsNonfiniteDataInvalidIdentityAndReversedRanges() throws {
        let history = try TemperatureHistory(url: databaseURL())
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try history.record(reading(10, room: value)))
            XCTAssertThrowsError(try history.record(reading(10, target: value)))
            XCTAssertThrowsError(try history.record(reading(value)))
            XCTAssertThrowsError(try history.record(OutdoorReading(date: Date(), cityID: 101, temperature: value)))
        }
        for device in ["", "bad\0identity"] { XCTAssertThrowsError(try history.record(reading(10, device: device))) }
        XCTAssertThrowsError(try history.record(OutdoorReading(date: Date(), cityID: 0, temperature: 10)))
        XCTAssertThrowsError(try history.room(deviceID: "sample-unit", since: Date(timeIntervalSince1970: 30), until: Date(timeIntervalSince1970: 10)))
        XCTAssertThrowsError(try history.outdoor(cityID: 101, since: Date(timeIntervalSince1970: .nan), until: Date()))
        XCTAssertTrue(try history.room(deviceID: "sample-unit", since: .distantPast, until: .distantFuture).isEmpty)
    }

    func testSQLValuesAreBoundAndNotInterpreted() throws {
        let history = try TemperatureHistory(url: databaseURL())
        let device = "synthetic'; DROP TABLE room_readings; --"
        try history.record(reading(10, device: device))
        try history.record(reading(20))
        XCTAssertEqual(try history.room(deviceID: device, since: .distantPast, until: .distantFuture).count, 1)
        XCTAssertEqual(try history.room(deviceID: "sample-unit", since: .distantPast, until: .distantFuture).count, 1)
    }

    func testCreatesPrivateDatabaseAndNewDirectoryWithoutChangingExistingParent() throws {
        let url = try databaseURL()
        let parent = url.deletingLastPathComponent().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o755])
        _ = try TemperatureHistory(url: url)
        func mode(_ path: URL) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as! NSNumber).intValue
        }
        XCTAssertEqual(try mode(url), 0o600)
        XCTAssertEqual(try mode(url.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try mode(parent), 0o755)
    }

    func testDatabaseErrorsAreReportedWithoutPrivatePath() throws {
        let directory = try databaseURL().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertThrowsError(try TemperatureHistory(url: directory)) { error in
            XCTAssertFalse(error.localizedDescription.contains(directory.path))
        }
    }

    func testRepairsDatabasePermissionsAndRejectsSymbolicLinks() throws {
        let url = try databaseURL()
        _ = try TemperatureHistory(url: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        _ = try TemperatureHistory(url: url)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let alias = url.deletingLastPathComponent().appendingPathComponent("alias.sqlite3")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        XCTAssertThrowsError(try TemperatureHistory(url: alias))
    }

    func testReadFailureDoesNotCreateAReplacementDatabase() throws {
        let url = try databaseURL()
        let history = try TemperatureHistory(url: url)
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try history.room(deviceID: "sample-unit", since: .distantPast, until: .distantFuture))
        XCTAssertThrowsError(try history.record(reading(10)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAllRangesQueryTheirSelectedHours() throws {
        let history = try TemperatureHistory(url: databaseURL())
        let now = Date(timeIntervalSince1970: 1_000_000)
        for hours in [3, 12, 24, 72, 168] {
            try history.record(reading(now.timeIntervalSince1970 - Double(hours * 3600)))
        }
        for (range, count) in zip(HistoryRange.allCases, 1...5) {
            XCTAssertEqual(try history.room(deviceID: "sample-unit", since: now.addingTimeInterval(-range.seconds), until: now).count, count)
            XCTAssertFalse(range.title.isEmpty)
        }
    }
}
