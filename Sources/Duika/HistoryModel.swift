import Foundation
import HeaterCore
import Observation

@MainActor @Observable final class HistoryModel {
    var range: HistoryRange = .threeHours
    private(set) var city: WeatherCity?
    private(set) var room = [RoomReading]()
    private(set) var outdoor = [OutdoorReading]()
    private(set) var plots = HistoryPlot(room: [], outdoor: [])
    private(set) var summary = HistorySummary(room: [], since: .distantPast, until: .distantPast)
    private(set) var storageError: String?
    private(set) var weatherError: String?
    private(set) var weatherBusy = false
    private(set) var end = Date()
    var start: Date { end.addingTimeInterval(-range.seconds) }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let store: TemperatureHistory?
    @ObservationIgnored private let fetch: @Sendable (WeatherCity) async throws -> OutdoorReading
    @ObservationIgnored private let search: @Sendable (String) async throws -> [WeatherCity]
    @ObservationIgnored private var deviceID: String?
    @ObservationIgnored private var lastRecorded: RoomReading?
    @ObservationIgnored private var collector: Task<Void, Never>?
    @ObservationIgnored private var weatherGeneration = 0

    init(defaults: UserDefaults = .standard, url: URL? = nil,
         fetch: @escaping @Sendable (WeatherCity) async throws -> OutdoorReading = { try await WeatherClient().current(city: $0) },
         search: @escaping @Sendable (String) async throws -> [WeatherCity] = { try await WeatherClient().searchCities($0) }) {
        self.defaults = defaults
        self.fetch = fetch
        self.search = search
        deviceID = defaults.string(forKey: "heaterDeviceID")
        city = defaults.data(forKey: "weatherCity").flatMap { try? JSONDecoder().decode(WeatherCity.self, from: $0) }
        let databaseURL = url ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Duika", isDirectory: true)
            .appendingPathComponent("temperatures.sqlite")
        do { store = try TemperatureHistory(url: databaseURL) }
        catch { store = nil; storageError = "Could not open temperature history." }
        reload()
    }

    deinit { collector?.cancel() }

    func record(_ state: HeaterSnapshot, at: Date = Date()) {
        deviceID = state.deviceID
        end = at
        guard let store else { return }
        let reading = RoomReading(date: at, deviceID: state.deviceID, room: state.temperature,
            target: state.target.map(Double.init), heating: state.heating, mode: state.mode, isOn: state.isOn)
        let changed = lastRecorded.map {
            $0.deviceID != reading.deviceID || $0.isOn != reading.isOn || $0.mode != reading.mode ||
            $0.target != reading.target || $0.heating != reading.heating || ($0.room == nil) != (reading.room == nil)
        } ?? true
        let elapsed = lastRecorded.map { at.timeIntervalSince($0.date) } ?? 60
        do {
            if changed || elapsed >= 60 || elapsed < 0 {
                try store.record(reading)
                lastRecorded = reading
            }
            reload(now: at)
        } catch { storageError = "Could not save temperature history." }
    }

    func reload(now: Date = Date()) {
        end = now
        defer {
            plots = HistoryPlot(room: room, outdoor: outdoor)
            summary = HistorySummary(room: room, since: start, until: end)
        }
        guard let store else { return }
        do {
            let room = try deviceID.map { try store.room(deviceID: $0, since: start, until: end) } ?? []
            let outdoor = try city.map { try store.outdoor(cityID: $0.id, since: start, until: end) } ?? []
            self.room = room
            self.outdoor = outdoor
            storageError = nil
        } catch {
            room = []
            outdoor = []
            storageError = "Could not read temperature history."
        }
    }

    func chooseCity(_ city: WeatherCity) {
        guard self.city != city else { return }
        let collecting = collector != nil
        stopCollection()
        self.city = city
        if let data = try? JSONEncoder().encode(city) { defaults.set(data, forKey: "weatherCity") }
        outdoor = []
        weatherError = nil
        reload()
        if collecting { startCollection() }
    }

    func searchCities(_ query: String) async throws -> [WeatherCity] { try await search(query) }

    func startCollection() {
        guard collector == nil else { return }
        collector = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.updateWeather()
                self?.reload()
                do { try await Task.sleep(for: .seconds(900)) }
                catch { return }
            }
        }
    }

    func stopCollection() {
        collector?.cancel()
        collector = nil
        weatherGeneration += 1
        weatherBusy = false
    }

    func updateWeather() async {
        guard let city, !weatherBusy else { return }
        let generation = weatherGeneration
        weatherBusy = true
        weatherError = nil
        defer { if generation == weatherGeneration { weatherBusy = false } }
        do {
            let reading = try await fetch(city)
            guard generation == weatherGeneration, self.city?.id == city.id, !Task.isCancelled else { return }
            guard reading.cityID == city.id else { throw HeaterError.invalid("Invalid weather response.") }
            do {
                try store?.record(reading)
                reload()
            } catch { storageError = "Could not save temperature history." }
        } catch is CancellationError {} catch {
            guard generation == weatherGeneration, !Task.isCancelled else { return }
            weatherError = "Could not update the weather. Try again later."
        }
    }
}
