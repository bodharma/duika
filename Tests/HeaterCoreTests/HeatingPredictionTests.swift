import Foundation
import XCTest
@testable import HeaterCore

struct PredictionFixture: Decodable {
    let epoch: Double
    let scenarios: [Scenario]
    struct Scenario: Decodable {
        let name: String, completedSessions: Int, spacingSeconds: Double, target: Double
        let knots: [[Double]], liveMinutes: Int, liveKnots: [[Double]]
        let expected: Expected
        struct Expected: Decodable {
            let completed: Int, evaluated: Int, eligible: Int, pairedCoverage: Double, etaEnabled: Bool, alert: Bool
            let maeMinutes: Double?, baselineMaeMinutes: Double?, lowerMinutes: Int?, upperMinutes: Int?, medianSeconds: Double?
            let alertEvaluated: Int?, alertRate: Double?, actualRise: Double?, typicalRise: Double?, comparisons: Int?
        }
    }
    static func load() throws -> Self {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/heating-prediction.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    func rows(_ scenario: Scenario, live: Bool = true) -> [RoomReading] {
        func sample(_ seconds: Double, _ value: Double, on: Bool = true) -> RoomReading {
            RoomReading(date: Date(timeIntervalSince1970: seconds), deviceID: "synthetic-unit", room: value,
                        target: scenario.target, heating: 65, mode: .auto, isOn: on)
        }
        func profile(_ start: Double, _ knots: [[Double]], _ minutes: Int) -> [RoomReading] {
            [sample(start - 60, knots[0][1], on: false)] + (0...minutes).map { minute in
                let right = knots.firstIndex { $0[0] >= Double(minute) } ?? knots.count - 1
                let a = knots[max(0, right - 1)], b = knots[right]
                let fraction = b[0] == a[0] ? 0 : (Double(minute) - a[0]) / (b[0] - a[0])
                return sample(start + Double(minute * 60), a[1] + (b[1] - a[1]) * fraction)
            }
        }
        var result = [RoomReading]()
        for index in 0..<scenario.completedSessions {
            let start = epoch + Double(index) * scenario.spacingSeconds
            let minutes = Int(scenario.knots.last![0])
            result += profile(start, scenario.knots, minutes)
            result.append(sample(start + Double((minutes + 1) * 60), scenario.knots.last![1], on: false))
        }
        if live { result += profile(epoch + Double(scenario.completedSessions) * scenario.spacingSeconds, scenario.liveKnots, scenario.liveMinutes) }
        return result
    }
    func now(_ scenario: Scenario) -> Date {
        Date(timeIntervalSince1970: epoch + Double(scenario.completedSessions) * scenario.spacingSeconds + Double(scenario.liveMinutes * 60))
    }
}

final class HeatingPredictionTests: XCTestCase {
    private func changed(_ row: RoomReading, date: Date? = nil, room: Double? = nil, target: Double? = nil,
                         heating: Int? = nil, mode: HeaterMode? = nil, device: String? = nil, isOn: Bool? = nil) -> RoomReading {
        RoomReading(date: date ?? row.date, deviceID: device ?? row.deviceID, room: room ?? row.room,
                    target: target ?? row.target, heating: heating ?? row.heating, mode: mode ?? row.mode, isOn: isOn ?? row.isOn)
    }
    func testSharedGoldenScenarios() throws {
        // Quantized linear completion is minute29: paired errors are model[0,1,1], baseline[0,1/3,2/3] minutes.
        let fixture = try PredictionFixture.load()
        for scenario in fixture.scenarios {
            let prediction = HeatingPrediction(room: fixture.rows(scenario), now: fixture.now(scenario))
            let expected = scenario.expected, validation = prediction.validation
            XCTAssertEqual(validation.completedSessions, expected.completed, scenario.name)
            XCTAssertEqual(validation.evaluatedSessions, expected.evaluated, scenario.name)
            XCTAssertEqual(validation.eligibleSessions, expected.eligible, scenario.name)
            XCTAssertEqual(validation.pairedCoverage, expected.pairedCoverage, accuracy: 0.000001, scenario.name)
            XCTAssertEqual(validation.enabled, expected.etaEnabled, scenario.name)
            XCTAssertEqual(prediction.lowerMinutes, expected.lowerMinutes, scenario.name)
            XCTAssertEqual(prediction.upperMinutes, expected.upperMinutes, scenario.name)
            XCTAssertEqual(prediction.medianSeconds, expected.medianSeconds, scenario.name)
            if let value = expected.maeMinutes { XCTAssertEqual(try XCTUnwrap(validation.modelMAE) / 60, value, accuracy: 0.000001, scenario.name) }
            if let value = expected.baselineMaeMinutes { XCTAssertEqual(try XCTUnwrap(validation.baselineMAE) / 60, value, accuracy: 0.000001, scenario.name) }
            XCTAssertEqual(prediction.alert != nil, expected.alert, scenario.name)
            if let value = expected.alertEvaluated { XCTAssertEqual(prediction.alertEvaluatedRuns, value) }
            if let value = expected.alertRate { XCTAssertEqual(prediction.historicalAlertRate, value) }
            if let value = expected.actualRise { XCTAssertEqual(prediction.alert?.actualRise, value) }
            if let value = expected.typicalRise { XCTAssertEqual(prediction.alert?.typicalRise, value) }
            if let value = expected.comparisons { XCTAssertEqual(prediction.alert?.comparisons, value) }
        }
    }

    func testFutureLiveCompletionAndInvalidTemperaturesCannotTrain() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0], now = f.now(s)
        let rows = f.rows(s)
        let future = rows.map { RoomReading(date: $0.date.addingTimeInterval(40 * 86400), deviceID: $0.deviceID,
            room: $0.room, target: $0.target, heating: $0.heating, mode: $0.mode, isOn: $0.isOn) }
        XCTAssertEqual(HeatingPrediction(room: rows + future, now: now).validation.completedSessions, 6)
        let afterCompletion = now.addingTimeInterval(20 * 60)
        let stillLive = rows + (11...30).map { minute in RoomReading(date: Date(timeIntervalSince1970: f.epoch + 6 * 86400 + Double(minute * 60)),
            deviceID: "synthetic-unit", room: 21.5, target: 22, heating: 65, mode: .auto, isOn: true) }
        XCTAssertEqual(HeatingPrediction(room: stillLive, now: afterCompletion).validation.completedSessions, 6)
        for value in [Double.nan, .infinity, -51, 101] {
            let invalid = rows.dropLast() + [RoomReading(date: now, deviceID: "synthetic-unit", room: value, target: 22, heating: 65, mode: .auto, isOn: true)]
            XCTAssertEqual(HeatingPrediction(room: Array(invalid), now: now).status, .unknown)
        }
    }

    func testCompletionUsesFirstPassageWithExactFiveMinuteBoundary() {
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        func prediction(early: Bool, reentry: Bool) -> HeatingPrediction {
            let times = [-60,0,60,120,180,240,299,300,360,420]
            let rows = times.map { seconds -> RoomReading in
                let room = seconds == 299 ? (early ? 21.5 : 21.4) : seconds == 240 && reentry ? 21.5 :
                    seconds == 300 && reentry ? 20.8 : seconds >= 300 ? 21.5 : 20
                return RoomReading(date: origin.addingTimeInterval(Double(seconds)), deviceID: "synthetic-unit", room: room,
                    target: 22, heating: 65, mode: .auto, isOn: seconds >= 0 && seconds < 420)
            }
            return HeatingPrediction(room: rows, now: origin.addingTimeInterval(420))
        }
        XCTAssertEqual(prediction(early: true, reentry: false).validation.completedSessions, 0)
        XCTAssertEqual(prediction(early: false, reentry: false).validation.completedSessions, 1)
        XCTAssertEqual(prediction(early: false, reentry: true).validation.completedSessions, 0)
    }

    func testCriticalObservationRecordingCapturesOnlyFirstPassageAndFirstCheckpoint() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func row(_ seconds: Int, _ room: Double = 20, on: Bool = true) -> RoomReading {
            RoomReading(date: start.addingTimeInterval(Double(seconds)), deviceID: "synthetic-unit", room: room,
                        target: 22, heating: 65, mode: .auto, isOn: on)
        }
        let initial = [row(-60, on: false)] + stride(from: 0, through: 240, by: 60).map { row($0, 20 + Double($0) / 300) }
        let result = HeatingPrediction(room: initial, now: start.addingTimeInterval(240))
        let first = row(255,21.5)
        XCTAssertTrue(result.requiresRecordingObservation(first))
        XCTAssertFalse(result.requiresRecordingObservation(row(240,21.5)))
        XCTAssertFalse(result.requiresRecordingObservation(row(331,21.5)))
        let consumed = result.updatingObservation(first, now: first.date)
        XCTAssertFalse(consumed.requiresRecordingObservation(row(270,21.6)))

        let cooling = [row(-60,21.1,on: false)] + stride(from: 0, through: 840, by: 60).map { row($0, $0 == 0 ? 21.1 : 20.9) } + [row(855,20.9)]
        let smallInitialDeficit = HeatingPrediction(room: cooling, now: start.addingTimeInterval(855))
        XCTAssertFalse(smallInitialDeficit.requiresRecordingObservation(row(870,21.5)))
        let checkpoint = row(900,20.8)
        XCTAssertTrue(smallInitialDeficit.requiresRecordingObservation(checkpoint))
        let afterCheckpoint = smallInitialDeficit.updatingObservation(checkpoint, now: checkpoint.date)
        XCTAssertFalse(afterCheckpoint.requiresRecordingObservation(row(915,20.6)))

        let fractionalStart = Date(timeIntervalSinceReferenceDate: 800_000_000.1234568)
        let shifted = cooling.map { reading in changed(reading, date: Date(timeIntervalSince1970:
            fractionalStart.timeIntervalSince1970 + reading.date.timeIntervalSince(start))) }
        let fractional = HeatingPrediction(room: shifted, now: fractionalStart.addingTimeInterval(856))
        XCTAssertTrue(fractional.requiresRecordingObservation(changed(checkpoint, date: fractionalStart.addingTimeInterval(900))))
    }

    func testEverySurfaceCanSuppressDisconnectedRestartAndStalePredictions() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0], rows = f.rows(s), now = f.now(s)
        XCTAssertEqual(HeatingPrediction(room: rows, now: now, connected: false).status, .offline)
        XCTAssertEqual(HeatingPrediction(room: rows, now: now, freshObservation: false).status, .freshObservation)
        XCTAssertEqual(HeatingPrediction(room: rows, now: now.addingTimeInterval(90)).status, .available)
        let stale = HeatingPrediction(room: rows, now: now.addingTimeInterval(90.01))
        XCTAssertEqual(stale.status, .stale)
        XCTAssertNil(stale.lowerMinutes)
        XCTAssertNil(stale.alert)
    }

    func testObservedStartsGapsUnknownStateAndDeviceBoundaries() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0], rows = f.rows(s), now = f.now(s)
        XCTAssertEqual(HeatingPrediction(room: rows.filter(\.isOn), now: now).validation.completedSessions, 0)
        for (offset, count) in [(30.0,6),(31.0,5)] {
            let edited = rows.map { $0.date.timeIntervalSince1970 == f.epoch + 300 ? changed($0, date: $0.date.addingTimeInterval(offset)) : $0 }
            XCTAssertEqual(HeatingPrediction(room: edited, now: now).validation.completedSessions, count)
        }
        for replacement in [changed(rows[6], heating: 999), changed(rows[6], device: "other-unit"),
                            changed(rows[6], date: rows[5].date)] {
            var edited = rows; edited[6] = replacement
            XCTAssertEqual(HeatingPrediction(room: edited, now: now).validation.completedSessions, 5)
        }
        let liveOff = f.epoch + 6 * 86400 - 60
        let withoutObservedLiveStart = rows.filter { $0.date.timeIntervalSince1970 != liveOff }
        XCTAssertEqual(HeatingPrediction(room: withoutObservedLiveStart, now: now).status, .available)
    }

    func testTenthsAndSafeTemperatureTargetBoundaries() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0], rows = f.rows(s), now = f.now(s), last = rows.last!
        func result(_ row: RoomReading) -> HeatingPrediction { HeatingPrediction(room: Array(rows.dropLast()) + [row], now: now) }
        XCTAssertEqual(result(changed(last, room: 21.04)).status, .available)
        XCTAssertEqual(result(changed(last, room: 21.05)).status, .nearTarget)
        for value in [Double.nan, .infinity, -Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude, 0.99, 37.01] {
            XCTAssertEqual(result(changed(last, target: value)).status, .unknown)
        }
        XCTAssertEqual(result(changed(last, room: -50)).status, .insufficientAnalogues)
        XCTAssertEqual(result(changed(last, room: 19.9)).status, .insufficientAnalogues)
        XCTAssertEqual(result(changed(last, room: 100)).status, .nearTarget)
        XCTAssertEqual(result(changed(last, room: 23, target: 24)).status, .available)
        XCTAssertEqual(result(changed(last, room: 23.1, target: 24.1)).status, .insufficientAnalogues)
        XCTAssertEqual(result(changed(last, isOn: false)).status, .off)
        XCTAssertEqual(result(changed(last, mode: .fan)).status, .nonAuto)
        XCTAssertEqual(HeatingPrediction.tenths(-0.05, -50...100), 0)
        XCTAssertEqual(HeatingPrediction.tenths(-0.15, -50...100), -1)
        XCTAssertEqual(HeatingPrediction.quantile([4,1,3,2], 10), 1)
        XCTAssertEqual(HeatingPrediction.quantile([4,1,3,2], 50), 2)
        XCTAssertEqual(HeatingPrediction.quantile([4,1,3,2], 90), 4)
    }

    func testOnlyLatestSixtyCompletedSessionsTrainAndIdleDoesNotBreakAutoRuns() throws {
        let f = try PredictionFixture.load(), source = f.scenarios[0]
        let s = PredictionFixture.Scenario(name: "capped", completedSessions: 65, spacingSeconds: 39_600,
            target: source.target, knots: source.knots, liveMinutes: source.liveMinutes, liveKnots: source.liveKnots, expected: source.expected)
        let rows = f.rows(s), result = HeatingPrediction(room: rows, now: f.now(s))
        XCTAssertEqual(result.validation.completedSessions, 60)
        XCTAssertEqual(result.analogueCount, 60)
        let idle = rows.map { row in changed(row, heating: Int(row.date.timeIntervalSince1970 / 60) % 2 == 0 ? 0 : 65) }
        let withoutBaseline = HeatingPrediction(room: idle, now: f.now(s))
        XCTAssertEqual(withoutBaseline.validation.completedSessions, 60)
        XCTAssertEqual(withoutBaseline.validation.evaluatedSessions, 0)
        XCTAssertFalse(withoutBaseline.validation.enabled)
    }

    func testIncompletePairCoverageAndPoorUpperSpreadCoverageWithholdEstimates() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0], now = f.now(s)
        let groups = f.rows(s).map { row -> RoomReading in
            let day = Int((row.date.timeIntervalSince1970 - f.epoch + 60) / 86400)
            let shift = day < 3 ? -2.0 : day < 6 ? 2.0 : 0.0
            return changed(row, room: row.room.map { $0 + shift }, target: row.target.map { $0 + shift })
        }
        let unpaired = HeatingPrediction(room: groups, now: now)
        XCTAssertEqual(unpaired.validation.eligibleSessions, 3)
        XCTAssertEqual(unpaired.validation.pairedCoverage, 0)
        XCTAssertFalse(unpaired.validation.enabled)
        var rows = [RoomReading]()
        for index in 0..<6 {
            let minutes = 25 + index * 5
            let profile = PredictionFixture.Scenario(name: "drifting", completedSessions: 1, spacingSeconds: 86400, target: 22,
                knots: [[0,20],[10,21],[Double(minutes - 1),21.4],[Double(minutes),21.5]], liveMinutes: 10, liveKnots: s.liveKnots, expected: s.expected)
            rows += f.rows(profile, live: false).map { changed($0, date: $0.date.addingTimeInterval(Double(index) * 86400)) }
        }
        rows += f.rows(s).filter { $0.date.timeIntervalSince1970 >= f.epoch + 6 * 86400 - 60 }
        let uncovered = HeatingPrediction(room: rows, now: now)
        XCTAssertLessThan(try XCTUnwrap(uncovered.validation.modelMAE), try XCTUnwrap(uncovered.validation.baselineMAE) * 0.8)
        XCTAssertEqual(uncovered.validation.strictWinFraction, 1)
        XCTAssertEqual(uncovered.validation.p90Coverage, 0)
        XCTAssertFalse(uncovered.validation.enabled)
    }

    func testExcessiveDurationWithholdsEvenAfterSuccessfulValidation() throws {
        let f = try PredictionFixture.load(), source = f.scenarios[0]
        let s = PredictionFixture.Scenario(name: "long", completedSessions: 6, spacingSeconds: 86400, target: 22,
            knots: [[0,20],[10,21],[299,21.4],[300,21.5]], liveMinutes: 10, liveKnots: source.liveKnots, expected: source.expected)
        let result = HeatingPrediction(room: f.rows(s), now: f.now(s))
        XCTAssertTrue(result.validation.enabled)
        XCTAssertEqual(result.status, .excessiveDuration)
        XCTAssertNil(result.upperMinutes)
    }

    func testWeatherUsesOnlyFreshPastObservationsAndFallsBackWhenFewerThanThreeMatch() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0], rows = f.rows(s), now = f.now(s)
        for count in [2,3,6] {
            var weather = (0..<6).map { index in OutdoorReading(date: Date(timeIntervalSince1970: f.epoch + Double(index) * 86400 + 600),
                cityID: 101, temperature: index < count ? 5 : 20) }
            weather.append(OutdoorReading(date: now, cityID: 101, temperature: 8))
            let result = HeatingPrediction(room: rows, outdoor: weather, now: now)
            XCTAssertEqual(result.weatherUsed, count >= 3)
            XCTAssertEqual(result.analogueCount, count >= 3 ? count : 6)
        }
        let past = (0..<6).map { index in OutdoorReading(date: Date(timeIntervalSince1970: f.epoch + Double(index) * 86400 + 600), cityID: 101, temperature: 5) }
        for (age, used) in [(1350.0,true),(1350.01,false),(-1.0,false)] {
            let result = HeatingPrediction(room: rows, outdoor: past + [OutdoorReading(date: now.addingTimeInterval(-age), cityID: 101, temperature: 5)], now: now)
            XCTAssertEqual(result.weatherUsed, used)
        }
    }

    func testAlertIsIndependentStableAndRequiresObservedStartAndEightyPercentHeating() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[3], rows = f.rows(s), now = f.now(s)
        let start = f.epoch + 10 * 86400
        let before = HeatingPrediction(room: rows, now: now.addingTimeInterval(-60))
        XCTAssertNil(before.alert)
        for (fanMinutes, enabled) in [(3,true),(4,false)] {
            let edited = rows.map { row in
                let elapsed = row.date.timeIntervalSince1970 - start
                return elapsed >= 0 && elapsed < Double(fanMinutes * 60) ? changed(row, heating: 0) : row
            }
            let result = HeatingPrediction(room: edited, now: now)
            XCTAssertEqual(result.alert != nil, enabled)
            XCTAssertFalse(result.validation.enabled)
        }
        let unobserved = rows.filter { $0.date.timeIntervalSince1970 != start - 60 }
        XCTAssertNil(HeatingPrediction(room: unobserved, now: now).alert)
        let extensionRows = (16...30).map { minute in changed(rows.last!, date: Date(timeIntervalSince1970: start + Double(minute * 60)), room: 20 + Double(minute - 15) / 10) }
        let completedLive = HeatingPrediction(room: rows + extensionRows, now: Date(timeIntervalSince1970: start + 1800))
        XCTAssertEqual(completedLive.status, .nearTarget)
        XCTAssertNotNil(completedLive.alert)
        XCTAssertEqual(completedLive.validation.completedSessions, 10)
        let off = changed(extensionRows.last!, date: Date(timeIntervalSince1970: start + 1860), isOn: false)
        XCTAssertNil(HeatingPrediction(room: rows + extensionRows + [off], now: off.date).alert)
    }

    func testHighRetrospectiveAlertFrequencyBlocksAnOtherwiseSlowLiveRun() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[3]
        var rows = f.rows(s).filter { $0.date.timeIntervalSince1970 < f.epoch + 9 * 86400 }
        let prototype = rows.first!
        for index in 9...11 {
            let start = f.epoch + Double(index) * 86400
            rows.append(changed(prototype, date: Date(timeIntervalSince1970: start - 60), isOn: false))
            for minute in 0...(index == 11 ? 15 : 30) {
                let temperature = index == 11 ? 20 - Double(minute) / 30 : minute <= 15 ? 20 : 20 + Double(minute - 15) / 10
                rows.append(changed(prototype, date: Date(timeIntervalSince1970: start + Double(minute * 60)), room: temperature, isOn: true))
            }
            if index < 11 { rows.append(changed(prototype, date: Date(timeIntervalSince1970: start + 1860), isOn: false)) }
        }
        let result = HeatingPrediction(room: rows, now: rows.last!.date)
        XCTAssertGreaterThan(try XCTUnwrap(result.historicalAlertRate), 0.2)
        XCTAssertNil(result.alert)
    }

    func testAlertWeatherFilterNeedsFiveComparisonsAndNeverConsultsFutureWeather() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[3], rows = f.rows(s), now = f.now(s)
        for (matches, expected) in [(4,10),(5,5)] {
            let past = (0..<10).map { index in OutdoorReading(date: Date(timeIntervalSince1970: f.epoch + Double(index) * 86400 + 900),
                cityID: 101, temperature: index < matches ? 5 : 20) }
            let result = HeatingPrediction(room: rows, outdoor: past + [OutdoorReading(date: now, cityID: 101, temperature: 8)], now: now)
            XCTAssertEqual(result.alert?.comparisons, expected)
            XCTAssertEqual(result.alert?.weatherUsed, matches >= 5)
            let future = HeatingPrediction(room: rows, outdoor: past + [OutdoorReading(date: now.addingTimeInterval(1), cityID: 101, temperature: 8)], now: now)
            XCTAssertEqual(future.alert?.comparisons, 10)
            XCTAssertEqual(future.alert?.weatherUsed, false)
        }
    }

    func testWithheldPredictionsClearCurrentMatchMetadataAndProjectionKeepsValidation() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0], rows = f.rows(s), now = f.now(s)
        let result = HeatingPrediction(room: rows, now: now)
        XCTAssertEqual(result.analogueCount, 6)
        let hidden = result.withholding(.offline)
        XCTAssertEqual(hidden.analogueCount, 0)
        XCTAssertFalse(hidden.weatherUsed)
        XCTAssertNil(hidden.medianSeconds)
        let updated = result.updatingObservation(changed(rows.last!, date: now.addingTimeInterval(15), room: 21.6), now: now.addingTimeInterval(15))
        XCTAssertEqual(updated.status, .nearTarget)
        XCTAssertEqual(updated.validation.evaluatedSessions, 3)
        XCTAssertNil(updated.lowerMinutes)
    }

    func testFreshProjectionUsesUTCPrecisionAcrossSQLiteDateRoundtrip() throws {
        let f = try PredictionFixture.load(), s = f.scenarios[0]
        let acceptedDate = Date(timeIntervalSinceReferenceDate: 800_000_000.1234568)
        let shift = acceptedDate.timeIntervalSince(f.now(s))
        var rows = f.rows(s).map { changed($0, date: $0.date.addingTimeInterval(shift)) }
        let accepted = changed(rows.last!, date: acceptedDate)
        rows[rows.count - 1] = changed(accepted, date: Date(timeIntervalSince1970: acceptedDate.timeIntervalSince1970))
        let fitted = HeatingPrediction(room: rows, now: acceptedDate.addingTimeInterval(1))
        let projected = fitted.updatingObservation(changed(accepted, room: 21.6), now: acceptedDate.addingTimeInterval(1))
        XCTAssertEqual(projected.status, .nearTarget)
        XCTAssertEqual(HeatingPrediction(room: rows, now: acceptedDate).medianSeconds, 900)
    }

    func testLongCompletedRunFollowedByShortAlternatingRunsRemainsFast() {
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let rows = (0...43_200).map { minute -> RoomReading in
            let on = minute > 0 && minute <= 20_160 || minute > 20_160 && minute % 2 == 0
            let temperature = minute <= 11 ? 20 + Double(max(0, minute - 1)) / 10 : minute <= 25 ? 21 + Double(minute - 11) / 35 : minute <= 20_160 ? 21.5 : 20
            return RoomReading(date: origin.addingTimeInterval(Double(minute * 60)), deviceID: "synthetic-unit", room: temperature,
                               target: 22, heating: 65, mode: .auto, isOn: on)
        }
        let began = Date(), result = HeatingPrediction(room: rows, now: rows.last!.date)
        let elapsed = Date().timeIntervalSince(began)
        XCTAssertEqual(result.validation.completedSessions, 1)
        XCTAssertLessThan(elapsed, 2)
        print(String(format: "Synthetic long-run benchmark: %d rows, %.3f seconds", rows.count, elapsed))
    }

    func testThirtyDaysOfMinuteRowsAndSixtySessionsAreBoundedAndFast() throws {
        let f = try PredictionFixture.load(), source = f.scenarios[0]
        let s = PredictionFixture.Scenario(name: "performance", completedSessions: 60, spacingSeconds: 39_600,
            target: source.target, knots: source.knots, liveMinutes: source.liveMinutes, liveKnots: source.liveKnots, expected: source.expected)
        let profiles = f.rows(s), now = f.now(s)
        var byDate = Dictionary(uniqueKeysWithValues: profiles.map { ($0.date,$0) })
        for minute in 0...43_200 {
            let date = now.addingTimeInterval(-Double(minute * 60))
            if byDate[date] == nil { byDate[date] = changed(profiles[0], date: date, isOn: false) }
        }
        let began = Date()
        let result = HeatingPrediction(room: Array(byDate.values), now: now)
        let elapsed = Date().timeIntervalSince(began)
        XCTAssertEqual(result.validation.completedSessions, 60)
        XCTAssertEqual(result.validation.evaluatedSessions, 57)
        XCTAssertEqual(result.status, .available)
        XCTAssertLessThan(elapsed, 2)
        print(String(format: "Synthetic prediction benchmark: %d rows, 60 sessions, %.3f seconds", byDate.count, elapsed))
    }
}
