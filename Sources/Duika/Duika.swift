import AppKit
import Foundation
import HeaterCore
import Observation
import OSLog
import SwiftUI

private let connectionLog = Logger(subsystem: "local.duika.mac", category: "connection")

private nonisolated func readHeater(_ client: HeaterClient) async throws -> HeaterSnapshot {
    try await client.read()
}

private nonisolated func writeHeater(_ client: HeaterClient, _ command: HeaterCommand) async throws -> HeaterSnapshot {
    try await client.set(command)
}

@main
struct DuikaEntry {
    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard !arguments.isEmpty else { DuikaApp.main(); return }
        Task.detached { await runCLI(arguments) }
        dispatchMain()
    }

    private static func runCLI(_ arguments: [String]) async {
        do {
            if arguments.count == 2, arguments[0] == "--status" {
                let status = try await HeaterClient(host: arguments[1]).read()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(status), as: UTF8.self))
            } else if arguments == ["--discover"] {
                let devices = try await HeaterDiscovery.find()
                for device in devices { print("\(device.host)  \(device.state.model)  \(device.state.name)") }
                if devices.isEmpty { throw HeaterError.invalid("No CX3120 found. Check its power and your home network.") }
            } else {
                throw HeaterError.invalid("Usage: Duika [--status IPv4 | --discover]")
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
        exit(0)
    }
}

@MainActor
struct DuikaApp: App {
    @State private var model: HeaterModel
    @State private var history: HistoryModel

    init() {
        connectionLog.info("Starting app connection")
        let history = HistoryModel()
        let model = HeaterModel(onReading: { [weak history] state, date in history?.record(state, at: date) },
                                onConnection: { [weak history] online in history?.setConnected(online) })
        _model = State(initialValue: model)
        _history = State(initialValue: history)
        model.start()
        history.startCollection()
    }

    var body: some Scene {
        MenuBarExtra {
            HeaterPanel(model: model, history: history)
        } label: {
            Image(systemName: model.online && model.snapshot?.isOn == true ? "heater.vertical.fill" : "heater.vertical")
        }
        .menuBarExtraStyle(.window)
        Window("Temperature history", id: "history") {
            HistoryView(model: history)
        }
        .defaultSize(width: 840, height: 690)
        .windowResizability(.contentMinSize)
    }
}

@MainActor @Observable
final class HeaterModel {
    var host: String
    private(set) var snapshot: HeaterSnapshot?
    private(set) var online = false {
        didSet { if online != oldValue { onConnection(online) } }
    }
    private(set) var busy = false
    private(set) var error: String?
    private(set) var timerWarning: String?
    private(set) var updatedAt: Date?
    var editingConnection = false
    @ObservationIgnored private var client: HeaterClient?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let finder: @Sendable () async throws -> [DiscoveredHeater]
    @ObservationIgnored private let reader: @Sendable (HeaterClient) async throws -> HeaterSnapshot
    @ObservationIgnored private let writer: @Sendable (HeaterClient, HeaterCommand) async throws -> HeaterSnapshot
    @ObservationIgnored private let onReading: @MainActor (HeaterSnapshot, Date) -> Void
    @ObservationIgnored private let onConnection: @MainActor (Bool) -> Void
    @ObservationIgnored private var pollingTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard,
         finder: @escaping @Sendable () async throws -> [DiscoveredHeater] = { try await HeaterDiscovery.find() },
         reader: @escaping @Sendable (HeaterClient) async throws -> HeaterSnapshot = readHeater,
         writer: @escaping @Sendable (HeaterClient, HeaterCommand) async throws -> HeaterSnapshot = writeHeater,
         onReading: @escaping @MainActor (HeaterSnapshot, Date) -> Void = { _, _ in },
         onConnection: @escaping @MainActor (Bool) -> Void = { _ in }) {
        self.defaults = defaults
        self.finder = finder
        self.reader = reader
        self.writer = writer
        self.onReading = onReading
        self.onConnection = onConnection
        host = defaults.string(forKey: "heaterHost") ?? ""
        if defaults.bool(forKey: "timerUncertain") {
            timerWarning = "The previous timer request is uncertain. Check the device timer in Philips Air+; it may still be active."
        }
    }

    func start() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func connect() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        online = false
        client = nil
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedID = defaults.string(forKey: "heaterDeviceID")
        let candidate = HeaterClient(host: address, deviceID: savedID)
        do {
            let state = try await reader(candidate)
            saveConnection(candidate, host: address, state: state)
        } catch { self.error = error.localizedDescription }
    }

    func discover() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        online = false
        client = nil
        error = nil
        do {
            try await search()
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }

    func refresh() async {
        guard !busy else { return }
        // Keep collecting from the verified connection while an address draft is open.
        if editingConnection {
            guard let client else { return }
            busy = true
            defer { busy = false }
            do { accept(try await reader(client)) }
            catch is CancellationError {} catch { online = false; self.error = error.localizedDescription }
            return
        }
        busy = true
        defer { busy = false }
        if !host.isEmpty {
            let candidate = client ?? HeaterClient(host: host, deviceID: defaults.string(forKey: "heaterDeviceID"))
            do {
                let state = try await reader(candidate)
                saveConnection(candidate, host: await candidate.host, state: state)
                return
            } catch is CancellationError { return }
            catch { online = false; client = nil }
        }
        error = nil
        do { try await search() }
        catch is CancellationError {} catch { online = false; self.error = error.localizedDescription }
    }

    func send(_ command: HeaterCommand) async {
        guard !busy, online, let client else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            accept(try await writer(client, command))
            if case .timer = command { clearTimerWarning() }
        } catch HeaterError.timerUncertain(let reason) {
            online = false
            timerWarning = reason
            defaults.set(true, forKey: "timerUncertain")
        }
        catch { online = false; self.error = error.localizedDescription }
    }

    private func accept(_ state: HeaterSnapshot) {
        let date = Date()
        snapshot = state
        online = true
        updatedAt = date
        error = nil
        if state.timer == 0, state.timerRemainingMinutes == 0, timerWarning != nil { clearTimerWarning() }
        onReading(state, date)
    }

    private func clearTimerWarning() {
        timerWarning = nil
        defaults.removeObject(forKey: "timerUncertain")
    }

    private func search() async throws {
        let devices = try await finder()
        try Task.checkCancellation()
        let savedID = defaults.string(forKey: "heaterDeviceID")
        let matches = devices.filter { savedID == nil || $0.state.deviceID == savedID }
        guard !matches.isEmpty else {
            throw HeaterError.invalid("Heater not found. Check its power and make sure it is on the same home network, then search again.")
        }
        guard matches.count == 1, let found = matches.first else {
            throw HeaterError.invalid("Several CX3120 heaters found. Select yours by entering its address manually.")
        }
        let candidate = HeaterClient(host: found.host, deviceID: found.state.deviceID)
        saveConnection(candidate, host: found.host, state: found.state)
    }

    private func saveConnection(_ candidate: HeaterClient, host: String, state: HeaterSnapshot) {
        client = candidate
        self.host = host
        accept(state)
        defaults.set(host, forKey: "heaterHost")
        defaults.set(state.deviceID, forKey: "heaterDeviceID")
        editingConnection = false
    }
}

struct HeaterPanel: View {
    @Bindable var model: HeaterModel
    var history: HistoryModel?
    @State private var manualAddress = false
    @Environment(\.openWindow) private var openWindow
    @State private var timerHours = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "heater.vertical.fill").font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Duika").font(.headline)
                    Text(model.snapshot?.model ?? "Philips CX3120").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("History") {
                    openWindow(id: "history")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }.buttonStyle(.borderless).font(.caption)
                if model.busy { ProgressView().controlSize(.small) }
                Circle().fill(model.online ? .green : .secondary).frame(width: 7, height: 7)
                    .accessibilityLabel(model.online ? "Connected" : "Disconnected")
            }

            if model.snapshot == nil || model.editingConnection {
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.busy ? "Searching your home network…" : "Duika finds your heater automatically on the same network as this Mac.")
                        .font(.callout)
                    Button("Find heater") { Task { await model.discover() } }
                        .buttonStyle(.borderedProminent)
                    DisclosureGroup("Manual address", isExpanded: $manualAddress) {
                        TextField("Heater IP address", text: $model.host)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { Task { await model.connect() } }
                        Button("Connect") { Task { await model.connect() } }
                    }
                    .onChange(of: manualAddress) { _, expanded in model.editingConnection = expanded }
                }.disabled(model.busy)
            } else if let state = model.snapshot {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.temperature.map { String(format: "%.1f °C", $0) } ?? "— °C")
                            .font(.system(size: 34, weight: .medium, design: .rounded)).monospacedDigit()
                        Text(model.online ? state.activity : "Disconnected · last known state")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await model.send(.power(!state.isOn)) }
                    } label: {
                        Image(systemName: "power").font(.title2).frame(width: 36, height: 36)
                    }
                    .buttonStyle(.bordered)
                    .tint(state.isOn ? .orange : .secondary)
                    .help(state.isOn ? "Turn off" : "Turn on")
                    .accessibilityLabel(state.isOn ? "Turn heater off" : "Turn heater on")
                    .disabled(!model.online || model.busy)
                }
                Divider()
                VStack(alignment: .leading, spacing: 14) {
                    Picker("Mode", selection: Binding(get: { state.mode?.rawValue ?? Int.min }, set: { raw in
                        if let mode = HeaterMode(rawValue: raw) { Task { await model.send(.mode(mode)) } }
                    })) {
                        if state.mode == nil { Text("Unknown").tag(Int.min) }
                        ForEach(HeaterMode.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Target temperature")
                            if state.mode != .auto { Text("Available in Auto mode").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button { changeTemperature(-1, state: state) } label: { Image(systemName: "minus") }
                            .accessibilityLabel("Decrease target temperature")
                            .disabled(state.mode != .auto || state.target == nil || state.target == 1)
                        Text(state.target.map { "\($0)°" } ?? "—").monospacedDigit().frame(minWidth: 30)
                        Button { changeTemperature(1, state: state) } label: { Image(systemName: "plus") }
                            .accessibilityLabel("Increase target temperature")
                            .disabled(state.mode != .auto || state.target == nil || state.target == 37)
                    }
                    Toggle("Oscillation · 45°", isOn: Binding(get: { state.oscillating ?? false }, set: { enabled in
                        Task { await model.send(.oscillation(enabled)) }
                    }))
                    .disabled(state.oscillating == nil)
                    .toggleStyle(.switch)
                }.disabled(!model.online || model.busy || !state.isOn)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Off timer")
                        Spacer()
                        Picker("Turn off after", selection: $timerHours) {
                            ForEach(1...12, id: \.self) { hours in
                                Text(hours == 1 ? "1 hour" : "\(hours) hours").tag(hours)
                            }
                        }.labelsHidden().frame(width: 100)
                        Button("Set") { Task { await model.send(.timer(hours: timerHours)) } }
                    }
                    HStack {
                        if let timer = state.timer, let remaining = state.timerRemainingMinutes,
                           timer != 0 || remaining == 0 {
                            Text(timer == 0 ? "No timer set" : "\(remaining) min remaining · reported")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Timer unavailable").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Cancel") { Task { await model.send(.timer(hours: 0)) } }
                            .disabled(state.timer == nil || state.timer == 0)
                    }
                    Text(!state.isOn
                        ? "Turn the heater on to set an off timer. Device timers set while off can turn it on later."
                        : state.timer != nil && state.timer != 0 && (state.timerRemainingMinutes ?? 0) <= 1
                            ? "The timer is about to expire. Wait for the heater's next state before changing it."
                            : "Keep the heater on while setting the timer. Other controllers can change its action.")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(!model.online || model.busy || !state.isOn || state.timer == nil ||
                          state.timerRemainingMinutes == nil ||
                          (state.timer == 0 && state.timerRemainingMinutes != 0) ||
                          (state.timer != 0 && (state.timerRemainingMinutes ?? 0) <= 1))
            }

            if let history { HeatingEstimateView(prediction: history.prediction, compact: true) }
            if let warning = model.timerWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Divider()
            HStack {
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh status").accessibilityLabel("Refresh status").disabled(model.busy)
                if let date = model.updatedAt {
                    Text(date, style: .time).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Connection") { model.editingConnection.toggle() }.disabled(model.busy)
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }.buttonStyle(.borderless)
        }
        .padding(18)
        .frame(width: 350)
        .onAppear { history?.refreshPresentation() }
        .task { await model.refresh() }
    }

    private func changeTemperature(_ delta: Int, state: HeaterSnapshot) {
        guard let target = state.target else { return }
        Task { await model.send(.temperature(target + delta)) }
    }
}
