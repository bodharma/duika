import AppKit
import Foundation
@testable import HeaterCore
import SwiftUI
import XCTest
@testable import Duika

@MainActor
final class HistoryViewTests: XCTestCase {
    func testNativeChartsRenderEveryRangeWithSyntheticData() throws {
        let name = "DuikaViewTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("history.sqlite3")
        let model = HistoryModel(defaults: defaults, url: url, fetch: { _ in throw CancellationError() })
        let city = try WeatherCity(id: 101, name: "Sample City", region: nil, country: "Sample Country", latitude: 0, longitude: 0)
        model.chooseCity(city)
        let store = try TemperatureHistory(url: url)
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        for minute in 0...180 where !(100...110).contains(minute) {
            let date = end.addingTimeInterval(Double(minute - 180) * 60)
            let state = try HeaterSnapshot(reported: [
                "D01S05": "CX3120/01", "DeviceId": "synthetic-unit", "D03102": 1,
                "D0310C": 0, "D0310E": minute < 90 ? 22 : 23,
                "D03224": 200 + minute % 30, "D0313F": minute % 30 < 15 ? 65 : -16,
            ])
            model.record(state, at: date)
            if minute % 15 == 0 {
                try store.record(OutdoorReading(date: date, cityID: 101, temperature: -10 + Double(minute) / 180))
            }
        }
        for range in HistoryRange.allCases {
            model.range = range
            model.reload(now: end)
            // ImageRenderer cannot render the AppKit-backed ScrollView container.
            let renderer = ImageRenderer(content: HistoryView(model: model).content.frame(width: 840, height: 1050)
                .background(Color.white).environment(\.colorScheme, .light))
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 840)
            XCTAssertEqual(image.height, 1050)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            XCTAssertGreaterThan(Set(pixels.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }).count, 10)
            if range == .threeHours, let path = ProcessInfo.processInfo.environment["DUIKA_SELF_CHECK_IMAGE"] {
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}
