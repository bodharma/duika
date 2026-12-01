import Foundation

public struct HistoryDay: Identifiable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let heatingSeconds: TimeInterval
    public let observedSeconds: TimeInterval
    public let minimum: Double?
    public let maximum: Double?
}

public struct HistorySummary: Sendable {
    public let heatingSeconds: TimeInterval
    public let observedSeconds: TimeInterval
    public let warmingRate: Double?
    public let minimum: Double?
    public let maximum: Double?
    public let days: [HistoryDay]

    public init(room: [RoomReading], since: Date, until: Date, calendar: Calendar = .current) {
        guard since.timeIntervalSince1970.isFinite, until.timeIntervalSince1970.isFinite, since <= until else {
            heatingSeconds = 0
            observedSeconds = 0
            warmingRate = nil
            minimum = nil
            maximum = nil
            days = []
            return
        }
        let rows = room.filter { $0.date.timeIntervalSince1970.isFinite }.sorted { $0.date < $1.date }
        typealias DayValues = (heating: TimeInterval, observed: TimeInterval, minimum: Double?, maximum: Double?)
        let empty: DayValues = (0, 0, nil, nil)
        var daily = [Date: DayValues]()
        let actual = rows.filter { $0.date >= since && $0.date <= until }
        let temperatures = actual.compactMap(\.room).filter(\.isFinite)
        for reading in actual {
            let day = calendar.startOfDay(for: reading.date)
            var values = daily[day] ?? empty
            if let temperature = reading.room, temperature.isFinite {
                values.minimum = min(values.minimum ?? temperature, temperature)
                values.maximum = max(values.maximum ?? temperature, temperature)
            }
            daily[day] = values
        }

        var heating: TimeInterval = 0, observed: TimeInterval = 0
        var runSeconds: TimeInterval = 0, runDelta = 0.0
        var warmingSeconds: TimeInterval = 0, warmingDelta = 0.0
        func finishRun() {
            if runSeconds >= 300 { warmingSeconds += runSeconds; warmingDelta += runDelta }
            runSeconds = 0
            runDelta = 0
        }
        for (left, right) in zip(rows, rows.dropFirst()) {
            let duration = right.date.timeIntervalSince(left.date)
            let known = duration > 0 && duration <= 90 && left.deviceID == right.deviceID &&
                Self.known(left) && Self.known(right)
            let active = left.isOn && [65, 66, 67].contains(left.heating ?? Int.min)
            let start = max(left.date, since), end = min(right.date, until)
            if known, start < end {
                observed += end.timeIntervalSince(start)
                if active { heating += end.timeIntervalSince(start) }
                var cursor = start
                while cursor < end {
                    guard let day = calendar.dateInterval(of: .day, for: cursor), day.end > cursor else { break }
                    let pieceEnd = min(day.end, end), seconds = pieceEnd.timeIntervalSince(cursor)
                    var values = daily[day.start] ?? empty
                    values.observed += seconds
                    if active { values.heating += seconds }
                    daily[day.start] = values
                    cursor = pieceEnd
                }
            }
            // Warming uses whole observed endpoints; clipped edge intervals contribute duration only.
            if known, active, left.date >= since, right.date <= until,
               let first = left.room, let last = right.room, first.isFinite, last.isFinite {
                runSeconds += duration
                runDelta += last - first
            } else { finishRun() }
        }
        finishRun()
        heatingSeconds = heating
        observedSeconds = observed
        let rate = warmingSeconds.isZero ? nil : warmingDelta / (warmingSeconds / 3600)
        warmingRate = rate?.isFinite == true ? rate : nil
        minimum = temperatures.min()
        maximum = temperatures.max()
        days = daily.sorted { $0.key < $1.key }.map { day, values in
            HistoryDay(date: day, heatingSeconds: values.heating, observedSeconds: values.observed,
                       minimum: values.minimum, maximum: values.maximum)
        }
    }

    private static func known(_ reading: RoomReading) -> Bool {
        !reading.isOn || [0, -16, 65, 66, 67].contains(reading.heating ?? Int.min)
    }
}

public enum HistoryCSV {
    public static func data(room: [RoomReading], outdoor: [OutdoorReading]) -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func timestamp(_ date: Date) -> String {
            date.timeIntervalSince1970.isFinite ? formatter.string(from: date) : ""
        }
        func number(_ value: Double?) -> String { value.flatMap { $0.isFinite ? String($0) : nil } ?? "" }
        typealias Row = (date: Date, source: Int, order: Int, fields: [String])
        let heaterRows: [Row] = room.enumerated().map { index, reading in
            (reading.date, 0, index, [timestamp(reading.date), "heater", number(reading.room), number(reading.target),
                number(reading.isOn && reading.mode == .auto ? reading.target : nil), "", reading.isOn ? "1" : "0",
                reading.mode.map { String($0.rawValue) } ?? "", reading.heating.map(String.init) ?? ""])
        }
        let weatherRows: [Row] = outdoor.enumerated().map { index, reading in
            (reading.date, 1, index, [timestamp(reading.date), "weather", "", "", "", number(reading.temperature), "", "", ""])
        }
        let rows = (heaterRows + weatherRows).sorted { left, right in
            let a = left.date.timeIntervalSince1970, b = right.date.timeIntervalSince1970
            let first = a.isFinite ? a : .infinity, second = b.isFinite ? b : .infinity
            if first != second { return first < second }
            if left.source != right.source { return left.source < right.source }
            return left.order < right.order
        }
        func escaped(_ field: String) -> String {
            guard field.contains(where: { ",\"\r\n".contains($0) }) else { return field }
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let header = "timestamp_utc,source,room_c,target_c,active_target_c,outdoor_c,power_on,mode,heating_status"
        let lines = [header] + rows.map { $0.fields.map(escaped).joined(separator: ",") }
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }
}

public enum HistoryHover {
    public static func room(_ readings: [RoomReading], at: Date) -> RoomReading? {
        nearest(readings, at: at, tolerance: 45, date: \.date)
    }

    public static func outdoor(_ readings: [OutdoorReading], at: Date) -> OutdoorReading? {
        nearest(readings, at: at, tolerance: 675, date: \.date)
    }

    private static func nearest<Reading>(_ readings: [Reading], at: Date, tolerance: TimeInterval,
                                         date: KeyPath<Reading, Date>) -> Reading? {
        guard at.timeIntervalSince1970.isFinite else { return nil }
        var result: Reading?
        var distance = tolerance
        for reading in readings {
            let timestamp = reading[keyPath: date], gap = abs(timestamp.timeIntervalSince(at))
            guard gap.isFinite, gap <= distance else { continue }
            if gap < distance || result == nil || timestamp < result![keyPath: date] {
                result = reading
                distance = gap
            }
        }
        return result
    }
}
