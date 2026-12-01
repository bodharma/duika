import AppKit
import Charts
import HeaterCore
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    @Bindable var model: HistoryModel
    @State private var choosingCity = false
    @State private var inspectedDate: Date?
    @State private var exportError: String?

    private var plots: HistoryPlot { model.plots }

    var body: some View {
        ScrollView { content }
            .frame(minWidth: 650, minHeight: 620)
            .onAppear { model.refreshPresentation() }
            .task {
                model.reload()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    model.reload()
                }
            }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Temperature history").font(.title2.bold())
                        Text("Measured near the heater · stored on this computer")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Export CSV") { exportCSV() }
                        .disabled(model.room.isEmpty && model.outdoor.isEmpty)
                    Button(model.city?.name ?? "Choose city", systemImage: "location") { choosingCity = true }
                        .popover(isPresented: $choosingCity) { CityChooser(model: model) }
                }
                Picker("Range", selection: $model.range) {
                    ForEach(HistoryRange.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: model.range) { _, _ in model.reload() }

                roomChart
                activityChart
                outdoorChart
                hoverDetails
                insights
                HeatingEstimateView(prediction: model.prediction)

                if let error = model.storageError { notice(error) }
                if let error = model.weatherError { notice(error) }
                if let exportError { notice(exportError) }
                Text("History is collected while Duika is running. Sleep, disconnections and missing readings leave gaps. The target appears only when the heater is on in Auto mode.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
    }

    private var roomChart: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                Label("Near heater", systemImage: "circle.fill").foregroundStyle(.blue)
                Label("Target · Auto", systemImage: "line.diagonal").foregroundStyle(.orange)
                Spacer()
                if let reading = model.room.last, let temperature = reading.room {
                    Text(String(format: "%.1f °C", temperature)).monospacedDigit()
                    Text(reading.date, style: .time).foregroundStyle(.secondary)
                }
            }.font(.caption)
            Chart {
                ForEach(plots.room) { point in
                    LineMark(x: .value("Time", point.date), y: .value("Near heater", point.value),
                             series: .value("Segment", "room-\(point.segment)"))
                        .foregroundStyle(.blue).symbol(.circle).symbolSize(7)
                }
                ForEach(plots.target) { point in
                    LineMark(x: .value("Time", point.date), y: .value("Auto target", point.value),
                             series: .value("Segment", "target-\(point.segment)"))
                        .foregroundStyle(.orange).interpolationMethod(.stepEnd)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        .symbol(.circle).symbolSize(7)
                }
                if let inspectedDate {
                    RuleMark(x: .value("Selected time", inspectedDate))
                        .foregroundStyle(.secondary).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .chartXScale(domain: model.start...model.end, range: .plotDimension(padding: 0))
            .chartYScale(domain: .automatic(includesZero: false))
            .chartYAxis { temperatureAxis }
            .chartYAxisLabel(position: .leading) { Text("°C") }
            .chartLegend(.hidden)
            .chartXSelection(value: $inspectedDate)
            .chartOverlay { hoverOverlay($0) }
            .frame(height: 210)
            .overlay { if plots.room.isEmpty && plots.target.isEmpty { empty("No readings for this range yet") } }
        }
    }

    private var activityChart: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                ForEach(HeatingActivity.allCases, id: \.self) { activity in
                    Label(activity.title, systemImage: "circle.fill").foregroundStyle(activity.color)
                }
            }.font(.caption2)
            Chart(plots.activity) { interval in
                RectangleMark(xStart: .value("From", interval.start), xEnd: .value("To", interval.end),
                              yStart: .value("State", 0), yEnd: .value("State", 1))
                    .foregroundStyle(interval.activity.color)
                    .accessibilityLabel(interval.activity.title)
            }
            .chartXScale(domain: model.start...model.end, range: .plotDimension(padding: 0))
            .chartYScale(domain: 0...1)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading, values: [0, 1]) { _ in
                    AxisValueLabel { Text(" ").frame(width: 36, alignment: .trailing) }
                }
            }
            .chartYAxisLabel(position: .leading) { Text("°C").hidden() }
            .frame(height: 14)
        }
    }

    private var outdoorChart: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(model.city.map { "Outdoor · \($0.displayName)" } ?? "Outdoor · choose a city")
                    .font(.caption).foregroundStyle(.teal)
                Spacer()
                if model.weatherBusy { ProgressView().controlSize(.mini) }
                if let reading = model.outdoor.last {
                    Text(String(format: "%.1f °C", reading.temperature)).font(.caption).monospacedDigit()
                }
            }
            Chart {
                ForEach(plots.outdoor) { point in
                    LineMark(x: .value("Time", point.date), y: .value("Outdoor", point.value),
                             series: .value("Segment", point.segment))
                        .foregroundStyle(.teal).symbol(.circle).symbolSize(10)
                }
                if let inspectedDate {
                    RuleMark(x: .value("Selected time", inspectedDate))
                        .foregroundStyle(.secondary).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .chartXScale(domain: model.start...model.end, range: .plotDimension(padding: 0))
            .chartYScale(domain: .automatic(includesZero: false))
            .chartYAxis { temperatureAxis }
            .chartYAxisLabel(position: .leading) { Text("°C") }
            .chartXSelection(value: $inspectedDate)
            .chartOverlay { hoverOverlay($0) }
            .frame(height: 100)
            .overlay { if plots.outdoor.isEmpty { empty(model.city == nil ? "Use Choose city above to find your city" : "Weather history starts after choosing a city") } }
            HStack(spacing: 4) {
                Link("Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
                Text("· weather model")
                if let reading = model.outdoor.last {
                    Text("·")
                    Text(reading.date, format: .dateTime.day().month().hour().minute())
                }
                Spacer()
                Link("Cities: GeoNames", destination: URL(string: "https://www.geonames.org/")!)
            }.font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .padding(8).background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
    }

    private var temperatureAxis: some AxisContent {
        AxisMarks(position: .leading) { value in
            AxisGridLine()
            AxisValueLabel {
                if let temperature = value.as(Double.self) {
                    Text(temperature, format: .number.precision(.fractionLength(0...1)))
                        .frame(width: 36, alignment: .trailing)
                }
            }
        }
    }

    private func notice(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
    }

    private func hoverOverlay(_ proxy: ChartProxy) -> some View {
        GeometryReader { geometry in
            Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    guard let frame = proxy.plotFrame else { return }
                    let plot = geometry[frame]
                    inspectedDate = plot.contains(location) ? proxy.value(atX: location.x - plot.minX, as: Date.self) : nil
                case .ended: inspectedDate = nil
                }
            }
        }
    }

    private var hoverDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let inspectedDate {
                if let reading = HistoryHover.room(model.room, at: inspectedDate) {
                    HStack {
                        Text("Near heater: \(temperature(reading.room))")
                        Text("Auto target: \(temperature(reading.isOn && reading.mode == .auto ? reading.target : nil))")
                        Text(reading.date, format: .dateTime.day().month().hour().minute().second()).foregroundStyle(.secondary)
                    }
                } else { Text("No nearby heater observation") }
                if let reading = HistoryHover.outdoor(model.outdoor, at: inspectedDate) {
                    HStack {
                        Text("Outdoor: \(temperature(reading.temperature))")
                        Text(reading.date, format: .dateTime.day().month().hour().minute()).foregroundStyle(.secondary)
                    }
                } else { Text("No nearby outdoor observation") }
            } else {
                Text("Hover over a temperature plot to inspect actual recorded readings.")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption).monospacedDigit().frame(height: 38, alignment: .leading)
    }

    private var insights: some View {
        let summary = model.summary
        return VStack(alignment: .leading, spacing: 12) {
            Divider()
            Text("Observed insights").font(.headline)
            HStack(alignment: .top, spacing: 22) {
                metric("Heating", duration(summary.heatingSeconds))
                metric("Known state", duration(summary.observedSeconds))
                metric("Room min / max", "\(temperature(summary.minimum)) / \(temperature(summary.maximum))")
                metric("Warming rate", summary.warmingRate.map { String(format: "%+.1f °C/h", $0) } ?? "—")
            }
            Text("Known-state coverage: \(Int(min(1, summary.observedSeconds / max(1, model.end.timeIntervalSince(model.start))) * 100))%. Both interval endpoints must have known states; gaps are excluded. Warming uses continuous heating runs of at least 5 minutes; negative values mean cooling.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Compare days").font(.subheadline.bold())
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 6) {
                GridRow {
                    Text("Day"); Text("Heating"); Text("Known state"); Text("Room min / max")
                }.font(.caption).foregroundStyle(.secondary)
                ForEach(summary.days) { day in
                    GridRow {
                        Text(day.date, format: .dateTime.weekday(.abbreviated).day().month())
                        Text(duration(day.heatingSeconds))
                        Text(duration(day.observedSeconds))
                        Text("\(temperature(day.minimum)) / \(temperature(day.maximum))")
                    }.font(.caption).monospacedDigit()
                }
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.bold()).monospacedDigit()
        }
    }

    private func temperature(_ value: Double?) -> String {
        value.map { String(format: "%.1f °C", $0) } ?? "—"
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes == 0 { return "\(Int(seconds))s" }
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    @MainActor private func exportCSV() {
        let data = HistoryCSV.data(room: model.room, outdoor: model.outdoor)
        let panel = NSSavePanel()
        panel.title = "Export history CSV"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "duika-history.csv"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
                exportError = nil
            } catch {
                exportError = "Could not save the CSV file. Choose another location and try again."
            }
        }
    }
}

struct HeatingEstimateView: View {
    let prediction: HeatingPrediction
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 8) {
            Text("Heating estimate").font(compact ? .caption.bold() : .headline)
            if let lower = prediction.lowerMinutes, let upper = prediction.upperMinutes {
                Text("\(lower)–\(upper) min to near Auto target").font(.callout.bold()).monospacedDigit()
            }
            Text(prediction.message).font(.caption).foregroundStyle(.secondary)
            if let alert = prediction.alert {
                Label(alert.message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                if !compact {
                    Text(String(format: "Observed rise %.1f °C · typical %.1f °C · %d comparisons", alert.actualRise, alert.typicalRise, alert.comparisons)).font(.caption)
                    Text(alert.weatherUsed ? "Alert comparisons use the weather filter." : "Weather was not used for the alert comparisons.").font(.caption2)
                }
            }
            if !compact {
                let validation = prediction.validation
                Text("\(validation.completedSessions) completed sessions · \(validation.evaluatedSessions)/\(validation.eligibleSessions) evaluated · \(Int(validation.pairedCoverage * 100))% paired coverage")
                    .font(.caption).monospacedDigit()
                if let model = validation.modelMAE, let baseline = validation.baselineMAE {
                    Text(String(format: "Walk-forward mean error %.1f min · warming-rate baseline %.1f min", model / 60, baseline / 60)).font(.caption)
                }
                if prediction.status == .available {
                    Text("\(prediction.analogueCount) ETA analogues · \(prediction.weatherUsed ? "weather filter used" : "weather not used")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text("\(prediction.alertEvaluatedRuns) alert replay runs").font(.caption2).foregroundStyle(.secondary)
                if let rate = prediction.historicalAlertRate {
                    Text(String(format: "Historical alert frequency %.0f%% — a frequency check, not a measured false-positive rate.", rate * 100))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text("Advisory near-heater sensor estimate, not whole-room temperature. The range is the spread of successful past heat-ups, not a confidence interval. Interrupted heat-ups are excluded; moving the heater, ventilation or sunlight can invalidate comparisons. Real-room accuracy is unverified until enough local sessions pass validation. No automatic action.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CityChooser: View {
    var model: HistoryModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [WeatherCity] = []
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Weather city").font(.headline)
            TextField("City name", text: $query).textFieldStyle(.roundedBorder)
            if busy { ProgressView().controlSize(.small) }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            ForEach(results) { city in
                Button {
                    model.chooseCity(city)
                    dismiss()
                } label: {
                    Text(city.displayName).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 4)
            }
            Text("The city name is sent to Open-Meteo for search; the selected city's coordinates are sent for weather.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(18).frame(width: 360)
        .task(id: query) {
            results = []
            message = nil
            busy = false
            guard query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { return }
            do {
                try await Task.sleep(for: .milliseconds(350))
                busy = true
                let cities = try await model.searchCities(query)
                try Task.checkCancellation()
                results = cities
                message = cities.isEmpty ? "City not found. Try another name." : nil
                busy = false
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                message = "Search unavailable. Check your internet connection and try again."
                busy = false
            }
        }
    }
}

private extension HeatingActivity {
    var color: Color {
        switch self {
        case .heating: .orange
        case .idle: .green
        case .fan: .blue
        case .off: .gray
        case .unknown: .secondary
        }
    }
}
