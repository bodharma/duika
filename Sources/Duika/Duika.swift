import AppKit
import Foundation
import HeaterCore
import Observation
import SwiftUI

@main
struct DuikaEntry {
    @MainActor static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard !arguments.isEmpty else { DuikaApp.main(); return }
        do {
            if arguments.count == 2, arguments[0] == "--status" {
                let status = try await HeaterClient(host: arguments[1]).read()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(status), as: UTF8.self))
            } else if arguments == ["--discover"] {
                let devices = try await HeaterDiscovery.find()
                for device in devices { print("\(device.host)  \(device.state.model)  \(device.state.name)") }
                if devices.isEmpty { throw HeaterError.invalid("CX3120 не знайдено. Вкажіть IP-адресу вручну.") }
            } else {
                throw HeaterError.invalid("Usage: Duika [--status IPv4 | --discover]")
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}

@MainActor
struct DuikaApp: App {
    @State private var model = HeaterModel()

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
    var host = UserDefaults.standard.string(forKey: "heaterHost") ?? ""
    private(set) var snapshot: HeaterSnapshot?
    private(set) var online = false
    private(set) var busy = false
    private(set) var error: String?
    private(set) var updatedAt: Date?
    var editingConnection = false
    @ObservationIgnored private var client: HeaterClient?

    func connect() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        online = false
        client = nil
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedID = UserDefaults.standard.string(forKey: "heaterDeviceID")
        let candidate = HeaterClient(host: address, deviceID: savedID)
        do {
            let state = try await candidate.read()
            client = candidate
            host = address
            accept(state)
            UserDefaults.standard.set(address, forKey: "heaterHost")
            UserDefaults.standard.set(state.deviceID, forKey: "heaterDeviceID")
            editingConnection = false
        } catch { self.error = error.localizedDescription }
    }

    func discover() async {
        guard !busy else { return }
        busy = true
        online = false
        error = nil
        do {
            let devices = try await HeaterDiscovery.find()
            if devices.count == 1, let found = devices.first { host = found.host }
            else if devices.isEmpty { throw HeaterError.invalid("CX3120 не знайдено. Вкажіть IP-адресу з Air+ або роутера.") }
            else { throw HeaterError.invalid("Знайдено кілька CX3120. Вкажіть IP-адресу потрібної дуйки.") }
            busy = false
            await connect()
        } catch {
            self.error = error.localizedDescription
            busy = false
        }
    }

    func refresh() async {
        guard !busy, !editingConnection else { return }
        guard let client else {
            if !host.isEmpty { await connect() }
            return
        }
        busy = true
        defer { busy = false }
        do { accept(try await client.read()) }
        catch { online = false; self.error = error.localizedDescription }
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
}

struct HeaterPanel: View {
    @Bindable var model: HeaterModel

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
                    Text("Mac і дуйка мають бути в одній мережі.").font(.callout)
                    TextField("IP-адреса дуйки", text: $model.host)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await model.connect() } }
                    HStack {
                        Button("Знайти") { Task { await model.discover() } }
                        Spacer()
                        Button("Підключити") { Task { await model.connect() } }.buttonStyle(.borderedProminent)
                    }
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
