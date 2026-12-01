import Foundation
import AppKit
import SwiftUI
import XCTest
@testable import Duika
@testable import HeaterCore

@MainActor final class HeatingPredictionModelTests: XCTestCase {
    private func setup() throws -> (UserDefaults, URL, [RoomReading], Date) {
        let suite = "PredictionTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite3"), store = try TemperatureHistory(url: url)
        defaults.set("synthetic-unit", forKey: "heaterDeviceID")
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 1)
        var rows = [RoomReading]()
        for index in 0...6 {
            let start = now.addingTimeInterval(Double(index - 6) * 86400 - 600)
            rows.append(RoomReading(date: start.addingTimeInterval(-60), deviceID: "synthetic-unit", room: 20, target: 22, heating: 65, mode: .auto, isOn: false))
            for minute in 0...(index == 6 ? 10 : 25) {
                let room = minute <= 10 ? 20 + Double(minute) / 10 : minute < 25 ? 21 + Double(minute - 10) / 35 : 21.5
                rows.append(RoomReading(date: start.addingTimeInterval(Double(minute * 60)), deviceID: "synthetic-unit", room: room, target: 22, heating: 65, mode: .auto, isOn: true))
            }
            if index < 6 { rows.append(RoomReading(date: start.addingTimeInterval(1560), deviceID: "synthetic-unit", room: 21.5, target: 22, heating: 65, mode: .auto, isOn: false)) }
        }
        for row in rows { try store.record(row) }
        return (defaults, url, rows, now)
    }
    private func snapshot(_ room: Double = 21, heating: Int = 65, isOn: Bool = true) throws -> HeaterSnapshot {
        try HeaterSnapshot(reported: ["D01S05":"CX3120/01", "DeviceId":"synthetic-unit", "D03102":isOn ? 1 : 0,
            "D0310C":0, "D0310E":22, "D0313F":heating, "D03224":Int(room * 10)])
    }
    func testRestartRequiresFreshObservationAndChartRangeDoesNotChangeLearning() throws {
        let (defaults,url,_,now) = try setup()
        let model = HistoryModel(defaults: defaults, url: url)
        XCTAssertEqual(model.prediction.status, .freshObservation)
        XCTAssertNil(model.prediction.lowerMinutes)
        model.record(try snapshot(), at: now)
        XCTAssertEqual(model.prediction.status, .available)
        XCTAssertEqual(model.prediction.validation.completedSessions, 6)
        XCTAssertEqual(model.prediction.lowerMinutes, 15)
        for range in HistoryRange.allCases {
            model.range = range; model.reload(now: now)
            XCTAssertEqual(model.prediction.validation.completedSessions, 6)
            XCTAssertEqual(model.prediction.lowerMinutes, 15)
        }
        let restarted = HistoryModel(defaults: defaults, url: url)
        XCTAssertEqual(restarted.prediction.status, .freshObservation)
        XCTAssertNil(restarted.prediction.alert)
    }
    func testDisconnectAndStaleSuppressionPreserveSessionContinuity() throws {
        let (defaults,url,_,now) = try setup()
        let model = HistoryModel(defaults: defaults, url: url)
        model.record(try snapshot(), at: now)
        model.setConnected(false, now: now.addingTimeInterval(15))
        XCTAssertEqual(model.prediction.status, .offline)
        XCTAssertNil(model.prediction.lowerMinutes)
        model.setConnected(true, now: now.addingTimeInterval(30))
        XCTAssertEqual(model.prediction.status, .freshObservation)
        model.record(try snapshot(), at: now.addingTimeInterval(30))
        XCTAssertEqual(model.prediction.status, .available)
        XCTAssertEqual(model.prediction.validation.completedSessions, 6)
        model.reload(now: now.addingTimeInterval(121))
        XCTAssertEqual(model.prediction.status, .stale)
        XCTAssertNil(model.prediction.lowerMinutes)
    }

    func testFreshTemperatureCrossingsRecordCriticalEntryAndProjectLaterPolls() throws {
        let (defaults,url,_,now) = try setup()
        let model = HistoryModel(defaults: defaults, url: url)
        model.record(try snapshot(), at: now)
        let count = model.room.count, validation = model.prediction.validation.completedSessions
        model.record(try snapshot(21.6), at: now.addingTimeInterval(15))
        XCTAssertEqual(model.prediction.status, .nearTarget)
        XCTAssertNil(model.prediction.lowerMinutes)
        XCTAssertEqual(model.room.count, count + 1)
        XCTAssertEqual(model.room.last?.room, 21.6)
        model.setConnected(false, now: now.addingTimeInterval(20))
        model.setConnected(true, now: now.addingTimeInterval(25))
        model.record(try snapshot(21), at: now.addingTimeInterval(30))
        XCTAssertEqual(model.prediction.status, .available)
        XCTAssertEqual(model.prediction.validation.completedSessions, validation)
        XCTAssertEqual(model.room.count, count + 1)
    }
    func testStorageFailureClearsPredictionAndAnotherDeviceNeverUsesOldLearning() throws {
        let (defaults,url,_,now) = try setup()
        let model = HistoryModel(defaults: defaults, url: url)
        model.record(try snapshot(), at: now)
        try FileManager.default.removeItem(at: url)
        model.reload(now: now)
        XCTAssertEqual(model.prediction.status, .storageUnavailable)
        XCTAssertNil(model.prediction.lowerMinutes)
        let other = try HeaterSnapshot(reported: ["D01S05":"CX3120/01", "DeviceId":"other-unit", "D03102":1,
            "D0310C":0, "D0310E":22, "D0313F":65, "D03224":210])
        let otherURL = url.deletingLastPathComponent().appendingPathComponent("other.sqlite3")
        let scoped = HistoryModel(defaults: defaults, url: otherURL)
        scoped.record(other, at: now)
        XCTAssertEqual(scoped.prediction.validation.completedSessions, 0)
        XCTAssertNil(scoped.prediction.lowerMinutes)
    }

    func testSelectedCityAndWeatherFailureCannotReuseAnotherCityWeather() async throws {
        let (defaults,url,rows,now) = try setup(), store = try TemperatureHistory(url: url)
        for row in rows where row.isOn {
            try store.record(OutdoorReading(date: row.date, cityID: 101, temperature: 5))
        }
        let model = HistoryModel(defaults: defaults, url: url, fetch: { _ in throw URLError(.notConnectedToInternet) })
        let city = try WeatherCity(id: 101, name: "Sample City", region: nil, country: "Sample Country", latitude: 0, longitude: 0)
        model.chooseCity(city)
        model.record(try snapshot(), at: now)
        XCTAssertTrue(model.prediction.weatherUsed)
        let other = try WeatherCity(id: 202, name: "Other City", region: nil, country: "Sample Country", latitude: 1, longitude: 1)
        model.chooseCity(other)
        XCTAssertFalse(model.prediction.weatherUsed)
        model.chooseCity(city)
        XCTAssertTrue(model.prediction.weatherUsed)
        await model.updateWeather()
        XCTAssertFalse(model.prediction.weatherUsed)
        XCTAssertNil(model.prediction.alert)
        XCTAssertNotNil(model.weatherError)
    }

    func testNativePredictionSurfacesRenderAvailableAndWithheldStates() throws {
        let (defaults,url,_,now) = try setup()
        let model = HistoryModel(defaults: defaults, url: url)
        model.record(try snapshot(), at: now)
        for compact in [false,true] {
            let renderer = ImageRenderer(content: HeatingEstimateView(prediction: model.prediction, compact: compact)
                .padding().frame(width: compact ? 350 : 840, height: compact ? 140 : 280)
                .background(Color.white).environment(\.colorScheme, .light))
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertGreaterThan(image.height, 100)
            if let directory = ProcessInfo.processInfo.environment["DUIKA_PREDICTION_IMAGE_DIR"] {
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(compact ? "compact.png" : "history-prediction.png"))
            }
        }
        let full = ImageRenderer(content: HistoryView(model: model).content.frame(width: 840, height: 1450)
            .background(Color.white).environment(\.colorScheme, .light))
        let fullImage = try XCTUnwrap(full.cgImage)
        if let directory = ProcessInfo.processInfo.environment["DUIKA_PREDICTION_IMAGE_DIR"] {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: fullImage).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("full-history.png"))
        }
        model.setConnected(false, now: now)
        XCTAssertEqual(model.prediction.status, .offline)
        let renderer = ImageRenderer(content: HeatingEstimateView(prediction: model.prediction).padding().frame(width: 840, height: 280))
        XCTAssertNotNil(renderer.cgImage)
    }

    func testStaleDeadlineRunsWhileWeatherIsPendingWithoutReload() async throws {
        let (defaults,url,rows,originalNow) = try setup()
        let oldNow = Date().addingTimeInterval(-89.5)
        let shift = oldNow.timeIntervalSince(originalNow)
        try FileManager.default.removeItem(at: url)
        let shiftedStore = try TemperatureHistory(url: url)
        for row in rows {
            try shiftedStore.record(RoomReading(date: row.date.addingTimeInterval(shift), deviceID: row.deviceID, room: row.room,
                target: row.target, heating: row.heating, mode: row.mode, isOn: row.isOn))
        }
        let gate = PendingPredictionWeather()
        let model = HistoryModel(defaults: defaults, url: url, fetch: { _ in await gate.wait() })
        let city = try WeatherCity(id: 101, name: "Sample City", region: nil, country: "Sample Country", latitude: 0, longitude: 0)
        model.chooseCity(city)
        model.record(try snapshot(), at: oldNow)
        XCTAssertEqual(model.prediction.status, .available)
        model.startCollection()
        for _ in 0..<100 where !model.weatherBusy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.weatherBusy)
        for _ in 0..<150 where model.prediction.status != .stale { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.prediction.status, .stale)
        XCTAssertNil(model.prediction.lowerMinutes)
        XCTAssertTrue(model.weatherBusy)
        model.stopCollection()
        await gate.finish()
    }

    func testNativeSlowWarningRendersIndependentlyOfETA() throws {
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        var rows = [RoomReading]()
        for index in 0...10 {
            let start = origin.addingTimeInterval(Double(index * 86400))
            for minute in -1...(index == 10 ? 15 : 31) {
                rows.append(RoomReading(date: start.addingTimeInterval(Double(minute * 60)), deviceID: "synthetic-unit",
                    room: index == 10 ? 20 : 20 + Double(max(0,min(30,minute))) / 20,
                    target: 22, heating: 65, mode: .auto, isOn: minute >= 0 && minute <= 30))
            }
        }
        let result = HeatingPrediction(room: rows, now: rows.last!.date)
        XCTAssertNotNil(result.alert)
        XCTAssertFalse(result.validation.enabled)
        let renderer = ImageRenderer(content: HeatingEstimateView(prediction: result).padding().frame(width: 840, height: 340)
            .background(Color.white).environment(\.colorScheme, .light))
        let image = try XCTUnwrap(renderer.cgImage)
        if let directory = ProcessInfo.processInfo.environment["DUIKA_PREDICTION_IMAGE_DIR"] {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("slow-warning.png"))
        }
    }

    func testActualEarlyFirstCrossingSurvivesDatabaseRefitWeatherAndRestart() async throws {
        let (defaults,url,_,_) = try setup()
        try FileManager.default.removeItem(at: url)
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 420)
        let model = HistoryModel(defaults: defaults, url: url, fetch: { city in OutdoorReading(date: Date(), cityID: city.id, temperature: 5) })
        model.record(try snapshot(20, isOn: false), at: start.addingTimeInterval(-60))
        for seconds in stride(from: 0, through: 405, by: 15) {
            let room = seconds <= 240 ? 20 + Double(seconds) / 300 : seconds == 255 ? 21.5 :
                seconds < 360 ? 20.9 + Double(seconds - 270) / 300 : 21.5
            model.record(try snapshot(room), at: start.addingTimeInterval(Double(seconds)))
        }
        model.record(try snapshot(21.5, isOn: false), at: start.addingTimeInterval(420))
        let saved = try TemperatureHistory(url: url).room(deviceID: "synthetic-unit", since: start, until: start.addingTimeInterval(420))
        XCTAssertTrue(saved.contains { $0.date == start.addingTimeInterval(255) && $0.room == 21.5 })
        XCTAssertFalse(saved.contains { $0.date == start.addingTimeInterval(360) })
        XCTAssertEqual(model.prediction.validation.completedSessions, 0)
        model.chooseCity(try WeatherCity(id: 101, name: "Sample City", region: nil, country: "Sample Country", latitude: 0, longitude: 0))
        await model.updateWeather()
        XCTAssertEqual(model.prediction.validation.completedSessions, 0)
        let restarted = HistoryModel(defaults: defaults, url: url)
        XCTAssertEqual(restarted.prediction.validation.completedSessions, 0)
    }

    func testActualFirstAlertCheckpointSurvivesRefitWeatherAndRestartInBothDirections() async throws {
        for (checkpointRoom, laterRoom, warning) in [(20.0,20.6,true),(20.6,20.0,false),(21.2,20.0,false)] {
            let (defaults,url,_,_) = try setup()
            try FileManager.default.removeItem(at: url)
            let store = try TemperatureHistory(url: url)
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 915)
            for index in 0..<10 {
                let past = start.addingTimeInterval(Double(index - 10) * 86400)
                for minute in -1...31 {
                    try store.record(RoomReading(date: past.addingTimeInterval(Double(minute * 60)), deviceID: "synthetic-unit",
                        room: 20 + Double(max(0,min(30,minute))) / 20, target: 22, heating: 65, mode: .auto, isOn: minute >= 0 && minute <= 30))
                }
            }
            for seconds in stride(from: -60, through: 840, by: 60) {
                try store.record(RoomReading(date: start.addingTimeInterval(Double(seconds)), deviceID: "synthetic-unit", room: 20,
                    target: 22, heating: 65, mode: .auto, isOn: seconds >= 0))
            }
            let model = HistoryModel(defaults: defaults, url: url, fetch: { city in OutdoorReading(date: Date(), cityID: city.id, temperature: 5) })
            model.record(try snapshot(20, heating: 66), at: start.addingTimeInterval(855))
            model.record(try snapshot(checkpointRoom, heating: 66), at: start.addingTimeInterval(900))
            XCTAssertEqual(model.prediction.alert != nil, warning)
            let saved = try store.room(deviceID: "synthetic-unit", since: start.addingTimeInterval(900), until: start.addingTimeInterval(900))
            XCTAssertEqual(saved.map(\.room), [checkpointRoom])
            model.record(try snapshot(laterRoom, heating: 67), at: start.addingTimeInterval(915))
            XCTAssertEqual(model.prediction.alert != nil, warning)
            model.chooseCity(try WeatherCity(id: 101, name: "Sample City", region: nil, country: "Sample Country", latitude: 0, longitude: 0))
            await model.updateWeather()
            XCTAssertEqual(model.prediction.alert != nil, warning)
            let restarted = HistoryModel(defaults: defaults, url: url)
            XCTAssertNil(restarted.prediction.alert)
            restarted.record(try snapshot(laterRoom, heating: 67), at: start.addingTimeInterval(930))
            XCTAssertEqual(restarted.prediction.alert != nil, warning)
        }
    }
}

private actor PendingPredictionWeather {
    private var continuation: CheckedContinuation<OutdoorReading, Never>?
    func wait() async -> OutdoorReading { await withCheckedContinuation { continuation = $0 } }
    func finish() { continuation?.resume(returning: OutdoorReading(date: Date(), cityID: 101, temperature: 5)); continuation = nil }
}
