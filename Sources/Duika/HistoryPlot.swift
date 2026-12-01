import Foundation
import HeaterCore

struct HistoryPoint: Identifiable {
    let id: Int
    let date: Date
    let value: Double
    let segment: Int
}

enum HeatingActivity: CaseIterable {
    case heating, idle, fan, off, unknown
    var title: String {
        switch self {
        case .heating: "Нагріває"
        case .idle: "Температуру досягнуто"
        case .fan: "Вентиляція"
        case .off: "Вимкнено"
        case .unknown: "Невідомо"
        }
    }
}

struct ActivityInterval: Identifiable {
    let id: Int
    let start: Date
    let end: Date
    let activity: HeatingActivity
}

struct HistoryPlot {
    let room: [HistoryPoint]
    let target: [HistoryPoint]
    let outdoor: [HistoryPoint]
    let activity: [ActivityInterval]
    init(room: [RoomReading], outdoor: [OutdoorReading]) {
        let room = room.sorted { $0.date < $1.date }
        let outdoor = outdoor.sorted { $0.date < $1.date }
        self.room = Self.downsample(Self.points(room, maxGap: 90, date: \.date, value: { $0.room }))
        let targets = Self.points(room, maxGap: 90, date: \.date, value: { $0.isOn && $0.mode == .auto ? $0.target : nil })
        self.target = targets.enumerated().compactMap { index, point in
            guard index > 0, index < targets.count - 1 else { return point }
            let previous = targets[index - 1], next = targets[index + 1]
            return point.segment != previous.segment || point.segment != next.segment ||
                point.value != previous.value || point.value != next.value ? point : nil
        }
        self.outdoor = Self.points(outdoor, maxGap: 1350, date: \.date, value: { $0.temperature })
        var intervals = [ActivityInterval]()
        for (reading, next) in zip(room, room.dropFirst()) {
            let duration = next.date.timeIntervalSince(reading.date)
            guard duration > 0, duration <= 90 else { continue }
            let activity: HeatingActivity
            if !reading.isOn { activity = .off }
            else {
                switch reading.heating {
                case 65, 66, 67: activity = .heating
                case -16: activity = .idle
                case 0: activity = .fan
                default: activity = .unknown
                }
            }
            if let last = intervals.last, last.activity == activity, last.end == reading.date {
                intervals[intervals.count - 1] = ActivityInterval(id: last.id, start: last.start, end: next.date, activity: activity)
            } else {
                intervals.append(ActivityInterval(id: intervals.count, start: reading.date, end: next.date, activity: activity))
            }
        }
        self.activity = intervals
    }

    private static func points<Reading>(_ readings: [Reading], maxGap: TimeInterval, date: KeyPath<Reading, Date>,
                                        value: (Reading) -> Double?) -> [HistoryPoint] {
        var result = [HistoryPoint]()
        var segment = 0
        var previous: Date?
        for reading in readings {
            let timestamp = reading[keyPath: date]
            guard timestamp.timeIntervalSince1970.isFinite, let value = value(reading), value.isFinite else {
                segment += 1
                previous = nil
                continue
            }
            if let previous, timestamp.timeIntervalSince(previous) > maxGap { segment += 1 }
            result.append(HistoryPoint(id: result.count, date: timestamp, value: value, segment: segment))
            previous = timestamp
        }
        return result
    }

    private static func downsample(_ points: [HistoryPoint]) -> [HistoryPoint] {
        guard points.count > 2000 else { return points }
        let bucketSize = Int(ceil(Double(points.count) / 500))
        var result = [HistoryPoint]()
        var bucket = [HistoryPoint]()
        func flush() {
            guard let first = bucket.first, let last = bucket.last,
                  let minimum = bucket.min(by: { $0.value < $1.value }),
                  let maximum = bucket.max(by: { $0.value < $1.value }) else { return }
            var seen = Set<Int>()
            result.append(contentsOf: [first, minimum, maximum, last].sorted { $0.id < $1.id }.filter { seen.insert($0.id).inserted })
            bucket.removeAll(keepingCapacity: true)
        }
        for point in points {
            if bucket.count >= bucketSize || bucket.first.map({ $0.segment != point.segment }) == true { flush() }
            bucket.append(point)
        }
        flush()
        return result
    }
}
