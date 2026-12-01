import AppKit
import Foundation
import HeaterCore
import Observation
import OSLog
import SwiftUI

private let connectionLog = Logger(subsystem: "local.duika.mac", category: "connection")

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
                if devices.isEmpty { throw HeaterError.invalid("CX3120 не знайдено. Перевірте живлення та домашню мережу.") }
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

    init() {
        connectionLog.info("Starting app connection")
        let model = HeaterModel()
        _model = State(initialValue: model)
        Task {
            connectionLog.info("Starting automatic discovery")
            await model.refresh()
            connectionLog.info("Automatic connection finished: \(model.online)")
        }
    }

    var body: some Scene {
        MenuBarExtra {
            HeaterPanel(model: model)
        } label: {
            Image(systemName: model.online && model.snapshot?.isOn == true ? "heater.vertical.fill" : "heater.vertical")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor @Observable
final class HeaterModel {
    var host: String
    private(set) var snapshot: HeaterSnapshot?
    private(set) var online = false
    private(set) var busy = false
    private(set) var error: String?
    private(set) var updatedAt: Date?
    var editingConnection = false
    @ObservationIgnored private var client: HeaterClient?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let finder: @Sendable () async throws -> [DiscoveredHeater]

    init(defaults: UserDefaults = .standard,
         finder: @escaping @Sendable () async throws -> [DiscoveredHeater] = { try await HeaterDiscovery.find() }) {
        self.defaults = defaults
        self.finder = finder
        host = defaults.string(forKey: "heaterHost") ?? ""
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
            let state = try await candidate.read()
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
        guard !busy, !editingConnection else { return }
        busy = true
        defer { busy = false }
        if !host.isEmpty {
            let candidate = client ?? HeaterClient(host: host, deviceID: defaults.string(forKey: "heaterDeviceID"))
            do {
                let state = try await candidate.read()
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
        do { accept(try await client.set(command)) }
        catch { online = false; self.error = error.localizedDescription }
    }

    private func accept(_ state: HeaterSnapshot) {
        snapshot = state
        online = true
        updatedAt = Date()
        error = nil
    }

    private func search() async throws {
        let devices = try await finder()
        try Task.checkCancellation()
        let savedID = defaults.string(forKey: "heaterDeviceID")
        let matches = devices.filter { savedID == nil || $0.state.deviceID == savedID }
        guard !matches.isEmpty else {
            throw HeaterError.invalid("Дуйку поки не знайдено. Перевірте живлення та спільну домашню мережу — пошук можна повторити.")
        }
        guard matches.count == 1, let found = matches.first else {
            throw HeaterError.invalid("Знайдено кілька CX3120. Уточніть прилад через адресу вручну.")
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
    @State private var manualAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "heater.vertical.fill").font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Дуйка").font(.headline)
                    Text(model.snapshot?.model ?? "Philips CX3120").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Circle().fill(model.online ? .green : .secondary).frame(width: 7, height: 7)
                    .accessibilityLabel(model.online ? "Підключено" : "Немає зв’язку")
            }

            if model.snapshot == nil || model.editingConnection {
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.busy ? "Шукаю дуйку в домашній мережі…" : "Дуйка знаходиться автоматично у спільній мережі з Mac.")
                        .font(.callout)
                    Button("Знайти дуйку") { Task { await model.discover() } }
                        .buttonStyle(.borderedProminent)
                    DisclosureGroup("Адреса вручну", isExpanded: $manualAddress) {
                        TextField("IP-адреса дуйки", text: $model.host)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { Task { await model.connect() } }
                        Button("Підключити") { Task { await model.connect() } }
                    }
                    .onChange(of: manualAddress) { _, expanded in model.editingConnection = expanded }
                }.disabled(model.busy)
            } else if let state = model.snapshot {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.temperature.map { String(format: "%.1f °C", $0) } ?? "— °C")
                            .font(.system(size: 34, weight: .medium, design: .rounded)).monospacedDigit()
                        Text(model.online ? state.activity : "Немає зв’язку · останній стан")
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
                    .help(state.isOn ? "Вимкнути" : "Увімкнути")
                    .accessibilityLabel(state.isOn ? "Вимкнути дуйку" : "Увімкнути дуйку")
                    .disabled(!model.online || model.busy)
                }
                Divider()
                VStack(alignment: .leading, spacing: 14) {
                    Picker("Режим", selection: Binding(get: { state.mode?.rawValue ?? Int.min }, set: { raw in
                        if let mode = HeaterMode(rawValue: raw) { Task { await model.send(.mode(mode)) } }
                    })) {
                        if state.mode == nil { Text("Невідомий").tag(Int.min) }
                        ForEach(HeaterMode.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Задана температура")
                            if state.mode != .auto { Text("Доступна в режимі Авто").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button { changeTemperature(-1, state: state) } label: { Image(systemName: "minus") }
                            .accessibilityLabel("Зменшити задану температуру")
                            .disabled(state.mode != .auto || state.target == nil || state.target == 1)
                        Text(state.target.map { "\($0)°" } ?? "—").monospacedDigit().frame(minWidth: 30)
                        Button { changeTemperature(1, state: state) } label: { Image(systemName: "plus") }
                            .accessibilityLabel("Збільшити задану температуру")
                            .disabled(state.mode != .auto || state.target == nil || state.target == 37)
                    }
                    Toggle("Поворот · 45°", isOn: Binding(get: { state.oscillating ?? false }, set: { enabled in
                        Task { await model.send(.oscillation(enabled)) }
                    }))
                    .disabled(state.oscillating == nil)
                    .toggleStyle(.switch)
                }.disabled(!model.online || model.busy || !state.isOn)
            }

            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Divider()
            HStack {
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Оновити стан").accessibilityLabel("Оновити стан").disabled(model.busy)
                if let date = model.updatedAt {
                    Text(date, style: .time).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Підключення") { model.editingConnection.toggle() }.disabled(model.busy)
                Button("Вийти") { NSApplication.shared.terminate(nil) }
            }.buttonStyle(.borderless)
        }
        .padding(18)
        .frame(width: 350)
        .task {
            await model.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await model.refresh()
            }
        }
    }

    private func changeTemperature(_ delta: Int, state: HeaterSnapshot) {
        guard let target = state.target else { return }
        Task { await model.send(.temperature(target + delta)) }
    }
}
