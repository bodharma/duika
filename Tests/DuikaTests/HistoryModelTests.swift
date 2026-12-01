import Foundation
import XCTest
@testable import Duika
@testable import HeaterCore

@MainActor final class HistoryModelTests: XCTestCase {
    private func context() throws -> (UserDefaults, URL) {
        let name = "DuikaHistoryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return (defaults, directory.appendingPathComponent("history.sqlite3"))
    }

    private func snapshot(id: String = "sample-unit", room: Int? = 200, target: Int? = 22,
                          heating: Int? = 65, mode: HeaterMode? = .auto, isOn: Bool = true) throws -> HeaterSnapshot {
        var fields: [String: Any] = ["D01S05": "CX3120/01", "DeviceId": id, "D03102": isOn ? 1 : 0]
        fields["D03224"] = room
        fields["D0310E"] = target
        fields["D0313F"] = heating
        fields["D0310C"] = mode?.rawValue
        return try HeaterSnapshot(reported: fields)
    }

    private func city(_ id: Int) throws -> WeatherCity {
        try WeatherCity(id: id, name: "Sample City", region: nil, country: "Sample Country", latitude: 12, longitude: 34)
    }

    func testSamplesEachMinuteAndImmediatelyOnActualStateChanges() throws {
        let (defaults, url) = try context()
        let model = HistoryModel(defaults: defaults, url: url)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        model.record(try snapshot(), at: start)
        model.record(try snapshot(room: 201), at: start.addingTimeInterval(59))
        model.record(try snapshot(room: 202), at: start.addingTimeInterval(60))
        model.record(try snapshot(target: 23), at: start.addingTimeInterval(61))
        model.record(try snapshot(target: 23, heating: -16), at: start.addingTimeInterval(62))
        model.record(try snapshot(target: 23, heating: -16, mode: .fan), at: start.addingTimeInterval(63))
        model.record(try snapshot(target: 23, heating: -16, mode: .fan, isOn: false), at: start.addingTimeInterval(64))
        XCTAssertEqual(model.room.map { $0.date.timeIntervalSince(start) }, [0, 60, 61, 62, 63, 64])
        XCTAssertEqual(model.room.map(\.room), [20, 20.2, 20, 20, 20, 20])
        XCTAssertEqual(model.room.last?.target, 23)
        XCTAssertFalse(model.room.last?.isOn ?? true)
        XCTAssertNil(model.storageError)
    }

    func testRestoresDeviceCityAndRangeFromSavedHistory() throws {
        let (defaults, url) = try context()
        defaults.set("sample-unit", forKey: "heaterDeviceID")
        defaults.set(try JSONEncoder().encode(city(101)), forKey: "weatherCity")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = try TemperatureHistory(url: url)
        for (id, hours) in [("sample-unit", 1), ("sample-unit", 4), ("other-unit", 1)] {
            try store.record(RoomReading(date: now.addingTimeInterval(-Double(hours * 3600)), deviceID: id,
                room: 20, target: 22, heating: -16, mode: .auto, isOn: true))
        }
        try store.record(OutdoorReading(date: now, cityID: 101, temperature: 5))
        try store.record(OutdoorReading(date: now, cityID: 202, temperature: 10))
        let model = HistoryModel(defaults: defaults, url: url)
        XCTAssertEqual(model.range, .threeHours)
        model.reload(now: now)
        XCTAssertEqual(model.city?.id, 101)
        XCTAssertEqual(model.room.count, 1)
        XCTAssertEqual(model.outdoor.map(\.temperature), [5])
        model.range = .twelveHours
        model.reload(now: now)
        XCTAssertEqual(model.room.count, 2)
        XCTAssertEqual(model.start, now.addingTimeInterval(-43_200))
    }

    func testNewDeviceStartsItsOwnSamplingAndView() throws {
        let (defaults, url) = try context()
        let model = HistoryModel(defaults: defaults, url: url)
        let now = Date()
        model.record(try snapshot(), at: now)
        model.record(try snapshot(id: "other-unit"), at: now.addingTimeInterval(1))
        XCTAssertEqual(model.room.map(\.deviceID), ["other-unit"])
        XCTAssertEqual(try TemperatureHistory(url: url).room(deviceID: "sample-unit", since: .distantPast, until: .distantFuture).count, 1)
    }

    func testDerivedHistoryRefreshesForRangeCityAndReadFailure() throws {
        let (defaults, url) = try context()
        let model = HistoryModel(defaults: defaults, url: url)
        let now = Date()
        for seconds in [-120.0, -60.0, 0.0] {
            model.record(try snapshot(), at: now.addingTimeInterval(seconds))
        }
        let store = try TemperatureHistory(url: url)
        try store.record(RoomReading(date: now.addingTimeInterval(-14_400), deviceID: "sample-unit",
            room: 10, target: 22, heating: 65, mode: .auto, isOn: true))
        try store.record(OutdoorReading(date: now, cityID: 101, temperature: -5))
        try store.record(OutdoorReading(date: now, cityID: 202, temperature: 10))
        model.chooseCity(try city(101))
        model.reload(now: now)
        XCTAssertEqual(model.plots.room.count, 3)
        XCTAssertEqual(model.summary.heatingSeconds, 120, accuracy: 0.001)
        XCTAssertEqual(model.summary.minimum, 20)
        XCTAssertEqual(model.plots.outdoor.map(\.value), [-5])

        model.range = .twelveHours
        model.reload(now: now)
        XCTAssertEqual(model.plots.room.count, 4)
        XCTAssertEqual(model.summary.minimum, 10)
        model.chooseCity(try city(202))
        XCTAssertEqual(model.plots.outdoor.map(\.value), [10])

        try FileManager.default.removeItem(at: url)
        model.reload(now: now)
        XCTAssertNotNil(model.storageError)
        XCTAssertTrue(model.plots.room.isEmpty)
        XCTAssertTrue(model.plots.outdoor.isEmpty)
        XCTAssertEqual(model.summary.observedSeconds, 0)
    }

    func testMissingRoomTransitionsRecordImmediatelyAndSplitThePlot() throws {
        let (defaults, url) = try context()
        let model = HistoryModel(defaults: defaults, url: url)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        model.record(try snapshot(), at: now)
        model.record(try snapshot(room: nil), at: now.addingTimeInterval(15))
        model.record(try snapshot(), at: now.addingTimeInterval(30))
        XCTAssertEqual(model.room.map { $0.date.timeIntervalSince(now) }, [0, 15, 30])
        XCTAssertEqual(HistoryPlot(room: model.room, outdoor: []).room.map(\.segment), [0, 1])
    }

    func testStorageFailureLeavesControlCallerRunningAndReportsError() throws {
        let (defaults, url) = try context()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: url)
        let model = HistoryModel(defaults: defaults, url: url)
        model.record(try snapshot())
        model.reload()
        XCTAssertNotNil(model.storageError)
        XCTAssertFalse(model.storageError?.contains(url.path) ?? true)
        XCTAssertTrue(model.room.isEmpty)
    }

    func testWeatherRecordsProviderTimeAndFailureDoesNotDiscardRoomSamples() async throws {
        let (defaults, url) = try context()
        let providerDate = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 120)
        let model = HistoryModel(defaults: defaults, url: url, fetch: { selected in
            OutdoorReading(date: providerDate, cityID: selected.id, temperature: -3)
        })
        model.chooseCity(try city(101))
        await model.updateWeather()
        XCTAssertEqual(model.outdoor.first?.date, providerDate)
        XCTAssertEqual(model.outdoor.map(\.temperature), [-3])
        XCTAssertFalse(model.weatherBusy)
        XCTAssertNil(model.weatherError)
        let saved = try JSONDecoder().decode(WeatherCity.self, from: XCTUnwrap(defaults.data(forKey: "weatherCity")))
        XCTAssertEqual(saved.id, 101)
        let failed = HistoryModel(defaults: defaults, url: url, fetch: { _ in throw URLError(.notConnectedToInternet) })
        failed.record(try snapshot())
        await failed.updateWeather()
        XCTAssertNotNil(failed.weatherError)
        XCTAssertEqual(failed.room.count, 1)
        XCTAssertFalse(failed.weatherBusy)
    }

    func testLateWeatherFromPreviousCityCannotPopulateNewCity() async throws {
        let (defaults, url) = try context()
        let gate = WeatherGate()
        let model = HistoryModel(defaults: defaults, url: url, fetch: { selected in
            if selected.id == 101 { return try await gate.wait() }
            return OutdoorReading(date: Date(), cityID: selected.id, temperature: 8)
        })
        model.chooseCity(try city(101))
        let first = Task { await model.updateWeather() }
        for _ in 0..<1000 { if await gate.isWaiting { break }; await Task.yield() }
        let waiting = await gate.isWaiting
        XCTAssertTrue(waiting)
        guard waiting else { first.cancel(); return }
        model.chooseCity(try city(202))
        await model.updateWeather()
        await gate.resolve(OutdoorReading(date: Date(), cityID: 101, temperature: -4))
        await first.value
        XCTAssertEqual(model.outdoor.map(\.cityID), [202])
        XCTAssertEqual(model.outdoor.map(\.temperature), [8])
        XCTAssertFalse(model.weatherBusy)
        XCTAssertTrue(try TemperatureHistory(url: url).outdoor(cityID: 101, since: .distantPast, until: .distantFuture).isEmpty)
    }

    func testCollectorRunsWithoutAWindowAndStartsOnlyOnce() async throws {
        let (defaults, url) = try context()
        defaults.set(try JSONEncoder().encode(city(101)), forKey: "weatherCity")
        let calls = WeatherCalls()
        let model = HistoryModel(defaults: defaults, url: url, fetch: { selected in
            await calls.called()
            return OutdoorReading(date: Date(), cityID: selected.id, temperature: 4)
        })
        model.startCollection()
        model.startCollection()
        defer { model.stopCollection() }
        for _ in 0..<1000 { if !model.outdoor.isEmpty { break }; await Task.yield() }
        XCTAssertEqual(model.outdoor.map(\.temperature), [4])
        let count = await calls.count
        XCTAssertEqual(count, 1)
    }
}

private actor WeatherGate {
    private var continuation: CheckedContinuation<OutdoorReading, any Error>?
    var isWaiting: Bool { continuation != nil }
    func wait() async throws -> OutdoorReading {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func resolve(_ reading: OutdoorReading) { continuation?.resume(returning: reading); continuation = nil }
}

private actor WeatherCalls {
    private(set) var count = 0
    func called() { count += 1 }
}
