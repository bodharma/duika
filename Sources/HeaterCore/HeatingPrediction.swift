import Foundation

public enum HeatingPredictionStatus: String, Sendable {
    case available, offline, freshObservation, stale, off, nonAuto, unknown, nearTarget
    case learning, insufficientAnalogues, validationFailed, excessiveDuration, storageUnavailable
    public var message: String {
        switch self {
        case .available: "Based on comparable completed heat-ups near this heater."
        case .offline: "Disconnected — heating estimate unavailable."
        case .freshObservation: "Waiting for a fresh heater observation."
        case .stale: "Latest heater observation is stale."
        case .off: "Heater is off."
        case .nonAuto: "Heating estimates require Auto mode."
        case .unknown: "Heater temperature or state is missing or unknown."
        case .nearTarget: "Auto target reached or less than 1 °C remaining."
        case .learning: "Learning from completed heat-ups."
        case .insufficientAnalogues: "Too few comparable heat-ups at this temperature."
        case .validationFailed: "Local validation has not passed every accuracy and coverage check."
        case .excessiveDuration: "Comparable heating time exceeds four hours."
        case .storageUnavailable: "Heating history is unavailable."
        }
    }
}

public struct HeatingValidation: Sendable {
    public private(set) var completedSessions: Int
    public private(set) var evaluatedSessions: Int
    public private(set) var eligibleSessions: Int
    public private(set) var pairedCheckpoints: Int
    public private(set) var pairedCoverage: Double
    public private(set) var modelMAE: TimeInterval?
    public private(set) var baselineMAE: TimeInterval?
    public private(set) var strictWinFraction: Double
    public private(set) var p90Coverage: Double
    public private(set) var enabled: Bool
}

public struct HeatingAlert: Sendable {
    public private(set) var runStart: Date
    public private(set) var actualRise: Double
    public private(set) var typicalRise: Double
    public private(set) var comparisons: Int
    public private(set) var weatherUsed: Bool
    public var message: String { "Warming is slower than comparable past sessions. Cause unknown." }
}

public struct HeatingPrediction: Sendable {
    public private(set) var status: HeatingPredictionStatus
    public private(set) var lowerMinutes: Int?
    public private(set) var upperMinutes: Int?
    public private(set) var medianSeconds: TimeInterval?
    public private(set) var analogueCount: Int
    public private(set) var weatherUsed: Bool
    public private(set) var validation: HeatingValidation
    public private(set) var alertEvaluatedRuns: Int
    public private(set) var historicalAlertRate: Double?
    public private(set) var alert: HeatingAlert?
    public var message: String {
        if status == .learning { return "Learning: \(validation.completedSessions)/6 completed heat-ups." }
        return status.message
    }

    private var context: Context?

    public init(room: [RoomReading], outdoor: [OutdoorReading] = [], now: Date = Date(),
                connected: Bool = true, freshObservation: Bool = true) {
        status = .learning; lowerMinutes = nil; upperMinutes = nil; medianSeconds = nil
        analogueCount = 0; weatherUsed = false; alertEvaluatedRuns = 0; historicalAlertRate = nil; alert = nil
        let epoch = now.timeIntervalSince1970
        let rows = room.filter { $0.date.timeIntervalSince1970.isFinite && $0.date.timeIntervalSince1970 <= epoch && $0.date.timeIntervalSince1970 >= epoch - 30 * 86400 }
            .sorted { $0.date < $1.date }
        let weather = outdoor.filter { $0.date <= now && $0.date.timeIntervalSince1970.isFinite && $0.temperature.isFinite }
            .sorted { $0.date < $1.date }
        let runs = Self.runs(rows)
        let completed = Array(runs.filter { !$0.live && $0.observed && $0.deficit >= 10 && $0.completion != nil }.suffix(60))
        validation = Self.validate(completed, weather)
        var alertCount = 0
        for run in runs where !run.live {
            guard let check = Self.checkpoint(run), check.point.target - check.point.room >= 10 else { continue }
            let prior = completed.filter { $0.end < run.start }
            if let check = Self.alertCheck(run, prior, weather) {
                alertEvaluatedRuns += 1
                if check.warning { alertCount += 1 }
            }
        }
        if alertEvaluatedRuns > 0 { historicalAlertRate = Double(alertCount) / Double(alertEvaluatedRuns) }
        context = Context(completed: completed, live: runs.last.flatMap { $0.live ? $0 : nil }, latest: rows.last, outdoor: weather)
        present(latest: rows.last, live: context?.live, now: now, connected: connected, freshObservation: freshObservation)
    }

    private mutating func present(latest: RoomReading?, live: Run?, now: Date, connected: Bool, freshObservation: Bool) {
        status = .learning; lowerMinutes = nil; upperMinutes = nil; medianSeconds = nil
        analogueCount = 0; weatherUsed = false; alert = nil
        let completed = context?.completed ?? [], weather = context?.outdoor ?? []
        guard connected else { status = .offline; return }
        guard freshObservation else { status = .freshObservation; return }
        guard let latest, latest.date.timeIntervalSince1970 <= now.timeIntervalSince1970,
              now.timeIntervalSince(latest.date) <= 90 else { status = .stale; return }
        guard latest.isOn else { status = .off; return }
        guard let mode = latest.mode else { status = .unknown; return }
        guard mode == .auto else { status = .nonAuto; return }
        guard let current = Self.sample(latest), Self.known(latest), let live else { status = .unknown; return }
        if alertEvaluatedRuns >= 5, let rate = historicalAlertRate, rate <= 0.2,
           let check = Self.alertCheck(live, completed.filter { $0.end < live.start }, weather), check.warning {
            alert = HeatingAlert(runStart: live.start, actualRise: Double(check.rise) / 10,
                                 typicalRise: Double(check.typical) / 10, comparisons: check.count, weatherUsed: check.weatherUsed)
        }
        let deficit = current.target - current.room
        guard deficit >= 10 else { status = .nearTarget; return }
        guard completed.count >= 6 else { return }
        guard validation.enabled else { status = .validationFailed; return }
        let matches = Self.analogues(current, completed, weather)
        analogueCount = matches.values.count; weatherUsed = matches.weather
        guard matches.values.count >= 3 else { status = .insufficientAnalogues; return }
        let low = Int(floor(Self.quantile(matches.values, 10) / 300)) * 5
        let high = max(low + 10, Int(ceil(Self.quantile(matches.values, 90) / 300)) * 5)
        guard high <= 240 else { status = .excessiveDuration; return }
        lowerMinutes = low; upperMinutes = high; medianSeconds = Self.quantile(matches.values, 50); status = .available
    }

    public func updatingObservation(_ reading: RoomReading, now: Date = Date()) -> Self {
        guard var context, let previous = context.latest, reading.deviceID == previous.deviceID,
              reading.date.timeIntervalSince1970.isFinite, reading.date.timeIntervalSince1970 <= now.timeIntervalSince1970 else { return withholding(.unknown) }
        let gap = reading.date.timeIntervalSince1970 - previous.date.timeIntervalSince1970
        guard gap >= 0, gap <= 90 else { return withholding(.freshObservation) }
        if let point = Self.sample(reading), var live = context.live, live.samples.last?.target == point.target {
            if live.samples.last?.date.timeIntervalSince1970 == point.date.timeIntervalSince1970 { live.replaceLast(point) }
            else { live.append(point) }
            context.live = live
        } else { context.live = nil }
        context.latest = reading
        var result = self
        result.context = context
        result.present(latest: reading, live: context.live, now: now, connected: true, freshObservation: true)
        return result
    }

    public func requiresRecordingObservation(_ reading: RoomReading) -> Bool {
        guard let context, let live = context.live, live.observed, let previous = context.latest,
              reading.deviceID == previous.deviceID, let point = Self.sample(reading),
              point.target == live.samples.last?.target else { return false }
        let gap = reading.date.timeIntervalSince1970 - previous.date.timeIntervalSince1970
        guard gap > 0, gap <= 90 else { return false }
        if live.deficit >= 10, live.firstPassage == nil, point.target - point.room <= 5 { return true }
        let origin = live.start.timeIntervalSince1970
        let elapsed = point.date.timeIntervalSince1970 - origin
        return previous.date.timeIntervalSince1970 - origin < 900 && elapsed >= 900 && elapsed <= 960
    }

    public func withholding(_ status: HeatingPredictionStatus) -> Self {
        var result = self
        result.status = status; result.lowerMinutes = nil; result.upperMinutes = nil; result.medianSeconds = nil; result.alert = nil; result.analogueCount = 0; result.weatherUsed = false
        return result
    }

    private struct Context: Sendable {
        let completed: [Run]
        var live: Run?
        var latest: RoomReading?
        let outdoor: [OutdoorReading]
    }
    private struct Sample: Sendable {
        let date: Date, room: Int, target: Int, heating: Bool
    }
    private struct Run: Sendable {
        var samples: [Sample]
        let observed: Bool
        var live = false
        var firstPassage: Int?
        var start: Date { samples[0].date }
        var deficit: Int { samples[0].target - samples[0].room }
        var completion: Int? {
            guard let firstPassage, samples[firstPassage].date.timeIntervalSince(start) >= 300 else { return nil }
            return firstPassage
        }
        mutating func append(_ point: Sample) {
            if firstPassage == nil, point.target - point.room <= 5 { firstPassage = samples.count }
            samples.append(point)
        }
        mutating func replaceLast(_ point: Sample) {
            let index = samples.count - 1
            if firstPassage == index { firstPassage = nil }
            samples[index] = point
            if firstPassage == nil, point.target - point.room <= 5 { firstPassage = index }
        }
        var end: Date { samples[completion ?? (samples.count - 1)].date }
    }
    static func tenths(_ value: Double?, _ bounds: ClosedRange<Double>) -> Int? {
        guard let value, value.isFinite, bounds.contains(value) else { return nil }
        return Int(floor(value * 10 + 0.5))
    }
    private static func known(_ row: RoomReading) -> Bool { !row.isOn || [0, -16, 65, 66, 67].contains(row.heating ?? Int.min) }
    private static func sample(_ row: RoomReading) -> Sample? {
        guard row.isOn, row.mode == .auto, known(row), let room = tenths(row.room, -50...100),
              let target = tenths(row.target, 1...37) else { return nil }
        return Sample(date: row.date, room: room, target: target, heating: [65,66,67].contains(row.heating ?? Int.min))
    }
    private static func runs(_ rows: [RoomReading]) -> [Run] {
        var result = [Run](), active: Run?, previous: RoomReading?
        func finish() { if let active { result.append(active) }; active = nil }
        for row in rows {
            if let point = sample(row) {
                let gap = previous.map { row.date.timeIntervalSince($0.date) } ?? .infinity
                if gap > 0, gap <= 90, previous?.deviceID == row.deviceID, active?.samples.last?.target == point.target {
                    active?.append(point)
                } else {
                    finish()
                    let observed = previous.map { prior in
                        gap > 0 && gap <= 90 && prior.deviceID == row.deviceID && known(prior) &&
                        (!prior.isOn || (prior.mode != nil && prior.mode != .auto) || tenths(prior.target, 1...37).map { $0 != point.target } == true)
                    } ?? false
                    active = Run(samples: [point], observed: observed, firstPassage: point.target - point.room <= 5 ? 0 : nil)
                }
            } else { finish() }
            previous = row
        }
        if var active { active.live = true; result.append(active) }
        return result
    }
    private static func weather(_ rows: [OutdoorReading], at date: Date) -> Double? {
        var low = 0, high = rows.count
        while low < high { let mid = (low + high) / 2; if rows[mid].date <= date { low = mid + 1 } else { high = mid } }
        guard low > 0, date.timeIntervalSince(rows[low - 1].date) <= 1350 else { return nil }
        return rows[low - 1].temperature
    }
    static func quantile(_ values: [Double], _ percent: Int) -> Double {
        values.sorted()[max(0, Int(ceil(Double(percent * values.count) / 100)) - 1)]
    }
    private static func analogues(_ current: Sample, _ sessions: [Run], _ outdoor: [OutdoorReading]) -> (values: [Double], weather: Bool) {
        let deficit = current.target - current.room
        var all = [Double](), filtered = [Double]()
        let currentWeather = weather(outdoor, at: current.date)
        for run in sessions where run.deficit >= deficit && abs(run.samples[0].target - current.target) <= 20 {
            guard let end = run.completion,
                  let match = run.samples[...end].first(where: { $0.target - $0.room <= deficit }),
                  abs(match.target - match.room - deficit) <= 3 else { continue }
            let remaining = run.samples[end].date.timeIntervalSince(match.date)
            guard remaining > 0 else { continue }
            all.append(remaining)
            if let currentWeather, let past = weather(outdoor, at: match.date), abs(currentWeather - past) <= 3 { filtered.append(remaining) }
        }
        return filtered.count >= 3 ? (filtered, true) : (all, false)
    }
    private static func baseline(_ sessions: [Run]) -> Double? {
        var seconds = 0.0, delta = 0.0
        for run in sessions {
            guard let completion = run.completion else { continue }
            var length = 0.0, rise = 0.0
            func flush() { if length >= 300 { seconds += length; delta += rise }; length = 0; rise = 0 }
            for (a,b) in zip(run.samples[...completion], run.samples[...completion].dropFirst()) {
                if a.heating { length += b.date.timeIntervalSince(a.date); rise += Double(b.room - a.room) / 10 }
                else { flush() }
            }
            flush()
        }
        let rate = delta / (seconds / 3600)
        return rate.isFinite && rate > 0 ? rate : nil
    }
    private static func validate(_ sessions: [Run], _ outdoor: [OutdoorReading]) -> HeatingValidation {
        var eligible = 0, evaluated = 0, paired = 0, covered = 0, wins = 0
        var modelTotal = 0.0, baselineTotal = 0.0
        for run in sessions {
            let prior = sessions.filter { $0.end < run.start }
            guard prior.count >= 3, let completion = run.completion else { continue }
            let rate = baseline(prior)
            var modelErrors = [Double](), baselineErrors = [Double](), hasEligible = false
            for elapsed in [0.0,600,1200] {
                guard let point = run.samples.first(where: { $0.date.timeIntervalSince(run.start) >= elapsed }),
                      point.date.timeIntervalSince(run.start) <= elapsed + 60, point.date < run.samples[completion].date,
                      point.target - point.room >= 10 else { continue }
                hasEligible = true
                let matches = analogues(point, prior, outdoor)
                guard matches.values.count >= 3, let rate else { continue }
                let actual = run.samples[completion].date.timeIntervalSince(point.date)
                modelErrors.append(abs(quantile(matches.values, 50) - actual))
                baselineErrors.append(abs((Double(point.target - point.room - 5) / 10) / rate * 3600 - actual))
                paired += 1
                if actual <= quantile(matches.values, 90) { covered += 1 }
            }
            if hasEligible { eligible += 1 }
            if !modelErrors.isEmpty {
                evaluated += 1
                let model = modelErrors.reduce(0,+) / Double(modelErrors.count), base = baselineErrors.reduce(0,+) / Double(baselineErrors.count)
                modelTotal += model; baselineTotal += base
                if model < base { wins += 1 }
            }
        }
        let coverage = eligible > 0 ? Double(evaluated) / Double(eligible) : 0
        let model = evaluated > 0 ? modelTotal / Double(evaluated) : nil, base = evaluated > 0 ? baselineTotal / Double(evaluated) : nil
        let winRate = evaluated > 0 ? Double(wins) / Double(evaluated) : 0, p90 = paired > 0 ? Double(covered) / Double(paired) : 0
        let enabled = sessions.count >= 6 && evaluated >= 3 && coverage >= 0.6 && winRate >= 0.6 && covered * 3 >= paired * 2 &&
            model != nil && base != nil && model! < base! && model! <= base! * 0.8
        return HeatingValidation(completedSessions: sessions.count, evaluatedSessions: evaluated, eligibleSessions: eligible,
            pairedCheckpoints: paired, pairedCoverage: coverage, modelMAE: model, baselineMAE: base,
            strictWinFraction: winRate, p90Coverage: p90, enabled: enabled)
    }
    private static func checkpoint(_ run: Run) -> (point: Sample, rise: Int)? {
        guard run.observed, let point = run.samples.first(where: { $0.date.timeIntervalSince(run.start) >= 900 }),
              point.date.timeIntervalSince(run.start) <= 960 else { return nil }
        var heating = 0.0
        let prefix = run.samples.prefix { $0.date <= point.date }
        for (a,b) in zip(prefix, prefix.dropFirst()) {
            if a.heating { heating += b.date.timeIntervalSince(a.date) }
        }
        guard heating / point.date.timeIntervalSince(run.start) >= 0.8 else { return nil }
        return (point, point.room - run.samples[0].room)
    }
    private static func alertCheck(_ run: Run, _ prior: [Run], _ outdoor: [OutdoorReading]) -> (warning: Bool, rise: Int, typical: Int, count: Int, weatherUsed: Bool)? {
        guard let check = checkpoint(run), check.point.target - check.point.room >= 10 else { return nil }
        var rises = [Double](), filtered = [Double]()
        let currentWeather = weather(outdoor, at: check.point.date)
        for past in prior where abs(past.deficit - run.deficit) <= 10 && abs(past.samples[0].target - run.samples[0].target) <= 20 {
            guard let observation = checkpoint(past) else { continue }
            rises.append(Double(observation.rise))
            if let currentWeather, let old = weather(outdoor, at: observation.point.date), abs(currentWeather - old) <= 3 { filtered.append(Double(observation.rise)) }
        }
        let weatherUsed = filtered.count >= 5
        if weatherUsed { rises = filtered }
        guard rises.count >= 5 else { return nil }
        let typical = Int(quantile(rises,50)), greater = rises.filter { $0 > Double(check.rise) }.count
        return (greater * 10 >= rises.count * 9 && typical - check.rise >= 5, check.rise, typical, rises.count, weatherUsed)
    }
}
