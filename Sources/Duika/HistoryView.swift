import AppKit
import Charts
import HeaterCore
import SwiftUI

struct HistoryView: View {
    @Bindable var model: HistoryModel
    @State private var choosingCity = false

    private var plots: HistoryPlot { HistoryPlot(room: model.room, outdoor: model.outdoor) }

    var body: some View {
        ScrollView { content }
            .frame(minWidth: 650, minHeight: 620)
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
                        Text("Історія температури").font(.title2.bold())
                        Text("Вимірювання біля дуйки · дані зберігаються на цьому комп’ютері")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.city?.name ?? "Вибрати місто", systemImage: "location") { choosingCity = true }
                        .popover(isPresented: $choosingCity) { CityChooser(model: model) }
                }
                Picker("Період", selection: $model.range) {
                    ForEach(HistoryRange.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: model.range) { _, _ in model.reload() }

                roomChart
                activityChart
                outdoorChart

                if let error = model.storageError { notice(error) }
                if let error = model.weatherError { notice(error) }
                Text("Історія накопичується, поки Duika працює. Сон, відсутність зв’язку та пропущені дані залишають розриви. Ціль показується лише в увімкненому режимі Авто.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
    }

    private var roomChart: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                Label("Біля дуйки", systemImage: "circle.fill").foregroundStyle(.blue)
                Label("Ціль · Авто", systemImage: "line.diagonal").foregroundStyle(.orange)
                Spacer()
                if let reading = model.room.last, let temperature = reading.room {
                    Text(String(format: "%.1f °C", temperature)).monospacedDigit()
                    Text(reading.date, style: .time).foregroundStyle(.secondary)
                }
            }.font(.caption)
            Chart {
                ForEach(plots.room) { point in
                    LineMark(x: .value("Час", point.date), y: .value("Біля дуйки", point.value),
                             series: .value("Відрізок", "room-\(point.segment)"))
                        .foregroundStyle(.blue).symbol(.circle).symbolSize(7)
                }
                ForEach(plots.target) { point in
                    LineMark(x: .value("Час", point.date), y: .value("Ціль Авто", point.value),
                             series: .value("Відрізок", "target-\(point.segment)"))
                        .foregroundStyle(.orange).interpolationMethod(.stepEnd)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        .symbol(.circle).symbolSize(7)
                }
            }
            .chartXScale(domain: model.start...model.end, range: .plotDimension(padding: 0))
            .chartYScale(domain: .automatic(includesZero: false))
            .chartYAxis { temperatureAxis }
            .chartYAxisLabel(position: .leading) { Text("°C") }
            .chartLegend(.hidden)
            .frame(height: 210)
            .overlay { if plots.room.isEmpty && plots.target.isEmpty { empty("Ще немає вимірювань за цей період") } }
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
                RectangleMark(xStart: .value("Від", interval.start), xEnd: .value("До", interval.end),
                              yStart: .value("Стан", 0), yEnd: .value("Стан", 1))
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
                Text(model.city.map { "Надворі · \($0.displayName)" } ?? "Надворі · виберіть місто")
                    .font(.caption).foregroundStyle(.teal)
                Spacer()
                if model.weatherBusy { ProgressView().controlSize(.mini) }
                if let reading = model.outdoor.last {
                    Text(String(format: "%.1f °C", reading.temperature)).font(.caption).monospacedDigit()
                }
            }
            Chart(plots.outdoor) { point in
                LineMark(x: .value("Час", point.date), y: .value("Надворі", point.value),
                         series: .value("Відрізок", point.segment))
                    .foregroundStyle(.teal).symbol(.circle).symbolSize(10)
            }
            .chartXScale(domain: model.start...model.end, range: .plotDimension(padding: 0))
            .chartYScale(domain: .automatic(includesZero: false))
            .chartYAxis { temperatureAxis }
            .chartYAxisLabel(position: .leading) { Text("°C") }
            .frame(height: 100)
            .overlay { if plots.outdoor.isEmpty { empty(model.city == nil ? "Пошук міста — кнопка вгорі" : "Погода накопичується після вибору міста") } }
            HStack(spacing: 4) {
                Link("Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
                Text("· модель погоди")
                if let reading = model.outdoor.last {
                    Text("·")
                    Text(reading.date, format: .dateTime.day().month().hour().minute())
                }
                Spacer()
                Link("Міста: GeoNames", destination: URL(string: "https://www.geonames.org/")!)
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
            Text("Місто для погоди").font(.headline)
            TextField("Назва міста", text: $query).textFieldStyle(.roundedBorder)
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
            Text("Назва міста надсилається Open-Meteo для пошуку; координати вибраного міста — для погоди.")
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
                message = cities.isEmpty ? "Місто не знайдено. Спробуйте іншу назву." : nil
                busy = false
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                message = "Пошук недоступний. Перевірте інтернет і повторіть спробу."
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
