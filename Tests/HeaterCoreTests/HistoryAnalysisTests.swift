import Foundation
import XCTest
@testable import HeaterCore

final class HistoryAnalysisTests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func reading(_ seconds: TimeInterval, room: Double? = 20, target: Double? = 22,
                         heating: Int? = 65, mode: HeaterMode? = .auto, isOn: Bool = true,
                         device: String = "sample-unit") -> RoomReading {
        RoomReading(date: date(seconds), deviceID: device, room: room, target: target,
                    heating: heating, mode: mode, isOn: isOn)
    }

    func testKnownDurationsRequireBothStatesAndDoNotExtendAcrossGapsOrTheLastSample() {
        let rows = [reading(0), reading(60, heating: -16), reading(120, heating: 0),
            reading(180, heating: nil, isOn: false), reading(240, heating: 999, isOn: false),
            reading(300, heating: nil), reading(360, heating: 66), reading(420, heating: 67), reading(540), reading(600)]
        let summary = HistorySummary(room: rows.reversed(), since: date(0), until: date(900), calendar: utc)
        XCTAssertEqual(summary.observedSeconds, 360)
        XCTAssertEqual(summary.heatingSeconds, 180)
        XCTAssertNil(summary.warmingRate)
    }

    func testClipsDurationsButUsesOnlyActualFiniteInRangeTemperatureSamples() {
        let rows = [reading(0, room: 99), reading(60, room: nil), reading(120, room: .infinity), reading(180, room: 18)]
        let summary = HistorySummary(room: rows, since: date(30), until: date(180), calendar: utc)
        XCTAssertEqual(summary.observedSeconds, 150)
        XCTAssertEqual(summary.heatingSeconds, 150)
        XCTAssertEqual(summary.minimum, 18)
        XCTAssertEqual(summary.maximum, 18)
        XCTAssertNil(summary.warmingRate)
    }

    func testExactNinetySecondIntervalsCountButDuplicatesAndLongerIntervalsDoNot() {
        let summary = HistorySummary(room: [reading(0), reading(0), reading(90), reading(180.01)],
                                     since: date(0), until: date(240), calendar: utc)
        XCTAssertEqual(summary.observedSeconds, 90)
        XCTAssertEqual(summary.heatingSeconds, 90)
    }

    func testInclusiveTemperatureBoundsAndEmptyOrInvalidRanges() {
        let rows = [reading(0, room: -1), reading(60, room: 21), reading(120, room: 25)]
        let point = HistorySummary(room: rows, since: date(60), until: date(60), calendar: utc)
        XCTAssertEqual(point.minimum, 21)
        XCTAssertEqual(point.maximum, 21)
        XCTAssertEqual(point.observedSeconds, 0)
        XCTAssertEqual(point.days.count, 1)
        for summary in [HistorySummary(room: [], since: date(0), until: date(120)),
                        HistorySummary(room: rows, since: date(120), until: date(0)),
                        HistorySummary(room: rows, since: date(.nan), until: date(120))] {
            XCTAssertEqual(summary.observedSeconds, 0)
            XCTAssertNil(summary.minimum)
            XCTAssertNil(summary.maximum)
            XCTAssertNil(summary.warmingRate)
            XCTAssertTrue(summary.days.isEmpty)
        }
    }

    func testWeightsSignedNetWarmingAcrossQualifyingRunsInsteadOfAveragingSlopes() throws {
        let shortFast = (0...5).map { reading(Double($0 * 60), room: 20 + Double($0)) }
        let longCooling = (0...10).map { reading(600 + Double($0 * 60), room: 30 - Double($0) * 0.2) }
        let summary = HistorySummary(room: shortFast + longCooling, since: date(0), until: date(1200), calendar: utc)
        XCTAssertEqual(try XCTUnwrap(summary.warmingRate), 12, accuracy: 0.000_001)
        let cooling = HistorySummary(room: (0...5).map { reading(Double($0 * 60), room: 20 - Double($0) * 0.2) },
                                     since: date(0), until: date(300), calendar: utc)
        XCTAssertEqual(try XCTUnwrap(cooling.warmingRate), -12, accuracy: 0.000_001)
    }

    func testWarmingRunCanEndAtAValidIdleOrOffObservation() throws {
        for last in [reading(300, room: 25, heating: -16), reading(300, room: 25, heating: nil, isOn: false)] {
            let rows = (0..<5).map { reading(Double($0 * 60), room: 20 + Double($0)) } + [last]
            let summary = HistorySummary(room: rows, since: date(0), until: date(300), calendar: utc)
            XCTAssertEqual(try XCTUnwrap(summary.warmingRate), 60, accuracy: 0.000_001)
            XCTAssertEqual(summary.heatingSeconds, 300)
        }
    }

    func testShortMissingUnknownAndGappedRunsDoNotProduceAWarmingRate() {
        let short = (0...4).map { reading(Double($0 * 60), room: 20 + Double($0)) }
        var missing = (0...8).map { reading(Double($0 * 60), room: 20 + Double($0)) }
        missing[4] = reading(240, room: nil)
        var unknown = (0...8).map { reading(Double($0 * 60), room: 20 + Double($0)) }
        unknown[4] = reading(240, room: 24, heating: nil)
        let gapped = short + (0...4).map { reading(600 + Double($0 * 60), room: 24 + Double($0)) }
        for rows in [short, missing, unknown, gapped] {
            XCTAssertNil(HistorySummary(room: rows, since: date(0), until: date(1000), calendar: utc).warmingRate)
        }
    }

    func testWarmingExcludesPartialEdgeIntervalsEvenWhenTheirCoverageReachesFiveMinutes() {
        let rows = (0...6).map { reading(Double($0 * 60), room: 20 + Double($0)) }
        let summary = HistorySummary(room: rows, since: date(30), until: date(330), calendar: utc)
        XCTAssertEqual(summary.heatingSeconds, 300)
        XCTAssertEqual(summary.observedSeconds, 300)
        XCTAssertNil(summary.warmingRate)
        XCTAssertEqual(summary.minimum, 21)
        XCTAssertEqual(summary.maximum, 25)
    }

    func testDailyRowsSplitIntervalsAtLocalMidnightAndKeepPartialSampleDays() throws {
        let midnight = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 1, day: 2))).timeIntervalSince1970
        let rows = [reading(midnight - 30, room: 10), reading(midnight + 30, room: 11), reading(midnight + 90, room: 12)]
        let summary = HistorySummary(room: rows, since: date(midnight - 15), until: date(midnight + 45), calendar: utc)
        XCTAssertEqual(summary.days.count, 2)
        XCTAssertEqual(summary.days.map(\.observedSeconds), [15, 45])
        XCTAssertEqual(summary.days.map(\.heatingSeconds), [15, 45])
        XCTAssertEqual(summary.days.map(\.minimum), [nil, 11])
        XCTAssertEqual(summary.days.map(\.maximum), [nil, 11])
        XCTAssertEqual(summary.days.map(\.date), [date(midnight - 86_400), date(midnight)])
        let unknown = HistorySummary(room: [reading(midnight + 30, room: nil, heating: nil)],
                                     since: date(midnight), until: date(midnight + 60), calendar: utc)
        XCTAssertEqual(unknown.days.count, 1)
        XCTAssertEqual(unknown.days.first?.observedSeconds, 0)
    }

    func testDailySplitsRespectSpringAndAutumnDaylightSavingDayLengths() throws {
        var calendar = utc
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        for (month, day, duration) in [(3, 29, 82_800), (10, 25, 90_000)] {
            let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: month, day: day)))
            let end = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: start))
            XCTAssertEqual(end.timeIntervalSince(start), Double(duration))
            let rows = stride(from: 0, through: duration, by: 60).map {
                reading(start.timeIntervalSince1970 + Double($0), heating: -16)
            }
            let summary = HistorySummary(room: rows, since: start, until: end, calendar: calendar)
            XCTAssertEqual(summary.days.map(\.observedSeconds), [Double(duration), 0])
            XCTAssertEqual(summary.observedSeconds, Double(duration))
            XCTAssertEqual(summary.days.map(\.date), [start, end])
        }
    }

    func testCSVHasNineRawColumnsUTCOrderAndNoPrivateIdentifiers() throws {
        let rooms = [reading(120, room: nil, target: 24, heating: nil, isOn: false, device: "not-exported,\"secret\"\r\n"),
                     reading(0, room: 20.5), reading(60, room: 21, target: 25, heating: 0, mode: .fan)]
        let weather = [OutdoorReading(date: date(0), cityID: 987654, temperature: -2.5),
                       OutdoorReading(date: date(90.125), cityID: 987654, temperature: 0)]
        let csv = try XCTUnwrap(String(data: HistoryCSV.data(room: rooms, outdoor: weather), encoding: .utf8))
        XCTAssertEqual(csv, """
            timestamp_utc,source,room_c,target_c,active_target_c,outdoor_c,power_on,mode,heating_status\r
            1970-01-01T00:00:00.000Z,heater,20.5,22.0,22.0,,1,0,65\r
            1970-01-01T00:00:00.000Z,weather,,,,-2.5,,,\r
            1970-01-01T00:01:00.000Z,heater,21.0,25.0,,,1,-127,0\r
            1970-01-01T00:01:30.125Z,weather,,,,0.0,,,\r
            1970-01-01T00:02:00.000Z,heater,,24.0,,,0,0,\r

            """)
        XCTAssertFalse(csv.contains("not-exported"))
        XCTAssertFalse(csv.contains("987654"))
        XCTAssertEqual(csv.components(separatedBy: "\r\n").dropLast().map { $0.components(separatedBy: ",").count }, [9, 9, 9, 9, 9, 9])
    }

    func testCSVKeepsMissingFieldsAndEveryRawDuplicateRow() throws {
        let rows = [reading(0, room: nil, target: nil, heating: nil, mode: nil), reading(0, room: 21)]
        let csv = try XCTUnwrap(String(data: HistoryCSV.data(room: rows, outdoor: []), encoding: .utf8))
        XCTAssertTrue(csv.contains("1970-01-01T00:00:00.000Z,heater,,,,,1,,\r\n"))
        XCTAssertEqual(csv.components(separatedBy: "\r\n").count, 4)
    }

    func testRoomHoverChoosesNearestActualRowIncludingMissingValuesAndOlderTies() throws {
        let rows = [reading(90, room: 30), reading(0, room: nil)]
        XCTAssertEqual(HistoryHover.room(rows, at: date(45))?.date, date(0))
        XCTAssertNil(try XCTUnwrap(HistoryHover.room(rows, at: date(45))).room)
        XCTAssertEqual(HistoryHover.room(rows, at: date(45.01))?.date, date(90))
        XCTAssertEqual(HistoryHover.room(rows, at: date(-45))?.date, date(0))
        XCTAssertNil(HistoryHover.room(rows, at: date(-45.01)))
        XCTAssertNil(HistoryHover.room([], at: date(0)))
        XCTAssertNil(HistoryHover.room(rows, at: date(.nan)))
    }

    func testOutdoorHoverUsesWeatherCadenceWithoutInterpolation() {
        let rows = [OutdoorReading(date: date(1350), cityID: 101, temperature: 30),
                    OutdoorReading(date: date(0), cityID: 101, temperature: -5)]
        XCTAssertEqual(HistoryHover.outdoor(rows, at: date(675))?.temperature, -5)
        XCTAssertEqual(HistoryHover.outdoor(rows, at: date(675.01))?.temperature, 30)
        XCTAssertNotNil(HistoryHover.outdoor(rows, at: date(-675)))
        XCTAssertNil(HistoryHover.outdoor(rows, at: date(-675.01)))
    }
}
