import Foundation

public struct WeatherCity: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let region: String?
    public let country: String
    public let latitude: Double
    public let longitude: Double

    public init(id: Int, name: String, region: String?, country: String, latitude: Double, longitude: Double) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let country = country.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = region?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id > 0, !name.isEmpty, !country.isEmpty,
              !([name, country] + (region.map { [$0] } ?? [])).contains(where: { $0.rangeOfCharacter(from: .controlCharacters) != nil }),
              latitude.isFinite, longitude.isFinite,
              (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw HeaterError.invalid("Некоректні дані міста.")
        }
        self.id = id
        self.name = name
        self.region = region?.isEmpty == false ? region : nil
        self.country = country
        self.latitude = latitude
        self.longitude = longitude
    }

    public var displayName: String { ([name] + (region.map { [$0] } ?? []) + [country]).joined(separator: ", ") }

    private enum CodingKeys: String, CodingKey {
        case id, name, country, latitude, longitude
        case region = "admin1"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: fields.decode(Int.self, forKey: .id), name: fields.decode(String.self, forKey: .name),
                      region: fields.decodeIfPresent(String.self, forKey: .region), country: fields.decode(String.self, forKey: .country),
                      latitude: fields.decode(Double.self, forKey: .latitude), longitude: fields.decode(Double.self, forKey: .longitude))
    }
}

public struct WeatherClient: Sendable {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func searchCities(_ name: String) async throws -> [WeatherCity] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 2 else { return [] }
        guard name.count <= 200, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw HeaterError.invalid("Введіть назву міста.")
        }
        let response: SearchResponse = try await get(host: "geocoding-api.open-meteo.com", path: "/v1/search", query: [
            URLQueryItem(name: "name", value: name), URLQueryItem(name: "count", value: "5"),
            URLQueryItem(name: "language", value: "uk"), URLQueryItem(name: "format", value: "json")])
        guard response.error != true else { throw Self.unavailable }
        return response.results ?? []
    }

    public func current(city: WeatherCity) async throws -> OutdoorReading {
        let response: CurrentResponse = try await get(host: "api.open-meteo.com", path: "/v1/forecast", query: [
            URLQueryItem(name: "latitude", value: String(city.latitude)), URLQueryItem(name: "longitude", value: String(city.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m"), URLQueryItem(name: "temperature_unit", value: "celsius"),
            URLQueryItem(name: "timeformat", value: "unixtime"), URLQueryItem(name: "timezone", value: "GMT"),
            URLQueryItem(name: "forecast_days", value: "1")])
        let now = Date().timeIntervalSince1970
        guard response.current.time.isFinite, (now - 7200...now + 900).contains(response.current.time),
              response.current.temperature.isFinite, (-100...70).contains(response.current.temperature),
              response.units.time == "unixtime", response.units.temperature == "°C" else { throw Self.unavailable }
        return OutdoorReading(date: Date(timeIntervalSince1970: response.current.time), cityID: city.id,
                              temperature: response.current.temperature)
    }

    private static var unavailable: HeaterError { .network("Не вдалося отримати погоду. Повторіть спробу пізніше.") }

    private func get<T: Decodable>(host: String, path: String, query: [URLQueryItem]) async throws -> T {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw Self.unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request, delegate: NoWeatherRedirects())
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  response.url?.scheme == "https", response.url?.host == host,
                  data.count <= 1_048_576 else { throw Self.unavailable }
            return try JSONDecoder().decode(T.self, from: data)
        } catch is CancellationError { throw CancellationError() }
        catch { throw Self.unavailable }
    }

    private struct SearchResponse: Decodable {
        let results: [WeatherCity]?
        let error: Bool?
    }

    private struct CurrentResponse: Decodable {
        struct Current: Decodable {
            let time: Double
            let temperature: Double
            enum CodingKeys: String, CodingKey { case time; case temperature = "temperature_2m" }
        }
        struct Units: Decodable {
            let time: String
            let temperature: String
            enum CodingKeys: String, CodingKey { case time; case temperature = "temperature_2m" }
        }
        let current: Current
        let units: Units
        enum CodingKeys: String, CodingKey { case current; case units = "current_units" }
    }
}

private final class NoWeatherRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
