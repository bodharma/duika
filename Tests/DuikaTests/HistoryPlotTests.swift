import Foundation
import XCTest
@testable import Duika
@testable import HeaterCore

final class HistoryPlotTests: XCTestCase {
    private func reading(_ time: TimeInterval, room: Double? = 20, target: Double? = 22,
                         heating: Int? = 65, mode: HeaterMode? = .auto, isOn: Bool = true) -> RoomReading {
        RoomReading(date: Date(timeIntervalSince1970: time), deviceID: "sample-unit", room: room,
                    target: target, heating: heating, mode: mode, isOn: isOn)
    }

    func testMissingSamplesAndLongIntervalsSplitRoomLines() {
        let plot = HistoryPlot(room: [reading(0), reading(60), reading(120, room: nil), reading(180), reading(300)], outdoor: [])
        XCTAssertEqual(plot.room.map { $0.date.timeIntervalSince1970 }, [0, 60, 180, 300])
        XCTAssertEqual(plot.room.map(\.segment), [0, 0, 1, 2])
        XCTAssertEqual(Set(plot.room.map(\.id)).count, 4)
    }

    func testTargetOnlyAppearsWhileOnAndAutoAndKeepsStepChanges() {
        let plot = HistoryPlot(room: [reading(0), reading(60), reading(120), reading(180, target: 24),
            reading(240, mode: .fan), reading(300), reading(360, isOn: false), reading(420, target: nil), reading(480)], outdoor: [])
        XCTAssertEqual(plot.target.map { $0.date.timeIntervalSince1970 }, [0, 120, 180, 300, 480])
        XCTAssertEqual(plot.target.map(\.value), [22, 22, 24, 22, 22])
        XCTAssertEqual(plot.target.map(\.segment), [0, 0, 0, 1, 3])
    }

    func testOutdoorGapsHaveTheirOwnCadenceAndActualTimestamp() {
        let plot = HistoryPlot(room: [], outdoor: [OutdoorReading(date: Date(timeIntervalSince1970: 0), cityID: 101, temperature: -4),
            OutdoorReading(date: Date(timeIntervalSince1970: 900), cityID: 101, temperature: -2),
            OutdoorReading(date: Date(timeIntervalSince1970: 2400), cityID: 101, temperature: 1)])
        XCTAssertEqual(plot.outdoor.map(\.segment), [0, 0, 1])
        XCTAssertEqual(plot.outdoor.map(\.value), [-4, -2, 1])
    }

    func testActivityUsesActualHeatingCodesAndNeverFillsUnknownTime() {
        let plot = HistoryPlot(room: [reading(0), reading(30, heating: 66), reading(60, heating: -16),
            reading(120, heating: 0), reading(180, heating: nil), reading(240, heating: 65, isOn: false),
            reading(300, heating: 67), reading(500)], outdoor: [])
        XCTAssertEqual(plot.activity.map(\.activity), [.heating, .idle, .fan, .unknown, .off])
        XCTAssertEqual(plot.activity.map { $0.start.timeIntervalSince1970 }, [0, 60, 120, 180, 240])
        XCTAssertEqual(plot.activity.map { $0.end.timeIntervalSince1970 }, [60, 120, 180, 240, 300])
    }

    func testAllReportedHeatingLevelsCountAsHeating() {
        for code in [65, 66, 67] {
            let plot = HistoryPlot(room: [reading(0, heating: code), reading(60)], outdoor: [])
            XCTAssertEqual(plot.activity.map(\.activity), [.heating])
        }
    }

    func testDownsamplingPreservesSpikesEndpointsAndGaps() {
        var readings = (0..<5000).map { reading(Double($0 * 60), room: 20) }
        readings[1234] = reading(Double(1234 * 60), room: 35)
        readings[2345] = reading(Double(2345 * 60), room: -5)
        readings[3000] = reading(Double(3000 * 60), room: nil)
        let plot = HistoryPlot(room: readings, outdoor: [])
        XCTAssertLessThanOrEqual(plot.room.count, 2008)
        XCTAssertEqual(plot.room.first?.date.timeIntervalSince1970, 0)
        XCTAssertEqual(plot.room.last?.date.timeIntervalSince1970, 299_940)
        XCTAssertTrue(plot.room.contains { $0.value == 35 })
        XCTAssertTrue(plot.room.contains { $0.value == -5 })
        XCTAssertEqual(Set(plot.room.map(\.segment)).count, 2)
        XCTAssertTrue(plot.room.contains { $0.date.timeIntervalSince1970 == 179_940 })
        XCTAssertTrue(plot.room.contains { $0.date.timeIntervalSince1970 == 180_060 })
    }
}
