import Foundation
import XCTest
@testable import HeaterCore

private final class OfflineWeatherProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

private final class WeatherFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures = [String: (Int, Data)]()
    nonisolated(unsafe) private static var requests = [String: URLRequest]()

    static func install(_ body: String, status: Int) -> String {
        let key = UUID().uuidString
        lock.withLock { fixtures[key] = (status, Data(body.utf8)) }
        return key
    }

    static func remove(_ key: String) {
        lock.withLock { fixtures.removeValue(forKey: key); requests.removeValue(forKey: key) }
    }

    static func request(_ key: String) -> URLRequest? { lock.withLock { requests[key] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let key = request.value(forHTTPHeaderField: "Fixture-Key"), let url = request.url,
              let (status, data) = Self.lock.withLock({ Self.fixtures[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        Self.lock.withLock { Self.requests[key] = request }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor final class WeatherClientTests: XCTestCase {
    private func fixture(_ body: String, status: Int = 200) -> (WeatherClient, String) {
        let key = WeatherFixtureProtocol.install(body, status: status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WeatherFixtureProtocol.self]
        configuration.httpAdditionalHeaders = ["Fixture-Key": key]
        let session = URLSession(configuration: configuration)
        addTeardownBlock {
            session.invalidateAndCancel()
            WeatherFixtureProtocol.remove(key)
        }
        return (WeatherClient(session: session), key)
    }

    private func city(_ id: Int = 101) throws -> WeatherCity {
        try WeatherCity(id: id, name: "Sample City", region: "Sample Region", country: "Sample Country",
                        latitude: 12.5, longitude: -34.25)
    }

    func testSearchEncodesNameAndDecodesCityDisambiguation() async throws {
        let (client, key) = fixture("""
            {"results":[{"id":101,"name":"Sample City","admin1":"Sample Region","country":"Sample Country","latitude":12.5,"longitude":-34.25}],"generationtime_ms":0.2}
            """)
        let cities = try await client.searchCities("  Sample & Місто  ")
        XCTAssertEqual(cities, [try city()])
        XCTAssertEqual(cities.first?.displayName, "Sample City, Sample Region, Sample Country")
        let request = try XCTUnwrap(WeatherFixtureProtocol.request(key))
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "geocoding-api.open-meteo.com")
        XCTAssertEqual(url.path, "/v1/search")
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query, ["name": "Sample & Місто", "count": "5", "language": "en", "format": "json"])
        XCTAssertGreaterThan(request.timeoutInterval, 0)
        XCTAssertLessThanOrEqual(request.timeoutInterval, 30)
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testNoMatchesAndShortSearchesStayEmpty() async throws {
        let (client, key) = fixture("{}")
        let short = try await client.searchCities(" x ")
        XCTAssertTrue(short.isEmpty)
        XCTAssertNil(WeatherFixtureProtocol.request(key))
        let noMatches = try await client.searchCities("Absent City")
        XCTAssertTrue(noMatches.isEmpty)
    }

    func testCurrentUsesProviderTimestampAndRequestedCity() async throws {
        let timestamp = Int(Date().timeIntervalSince1970) - 120
        let (client, key) = fixture("""
            {"latitude":12.5,"longitude":-34.25,"utc_offset_seconds":0,
             "current_units":{"time":"unixtime","interval":"seconds","temperature_2m":"°C"},
             "current":{"time":\(timestamp),"interval":900,"temperature_2m":-4.25}}
            """)
        let observation = try await client.current(city: city(202))
        XCTAssertEqual(observation.cityID, 202)
        XCTAssertEqual(observation.temperature, -4.25)
        XCTAssertEqual(observation.date.timeIntervalSince1970, Double(timestamp))
        let url = try XCTUnwrap(WeatherFixtureProtocol.request(key)?.url)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "api.open-meteo.com")
        XCTAssertEqual(url.path, "/v1/forecast")
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query, ["latitude":"12.5", "longitude":"-34.25", "current":"temperature_2m",
                               "temperature_unit":"celsius", "timeformat":"unixtime", "timezone":"GMT", "forecast_days":"1"])
    }

    func testRejectsMalformedWeatherAndWrongUnits() async throws {
        for body in ["not json", "{}", "{\"error\":true}",
                     "{\"current\":{\"time\":1700000100,\"temperature_2m\":null}}",
                     "{\"current\":{\"time\":\"today\",\"temperature_2m\":10}}",
                     "{\"current\":{\"time\":1700000100,\"temperature_2m\":true}}",
                     "{\"current_units\":{\"time\":\"unixtime\",\"temperature_2m\":\"°F\"},\"current\":{\"time\":1700000100,\"temperature_2m\":70}}"] {
            let (client, _) = fixture(body)
            do {
                _ = try await client.current(city: city())
                XCTFail("Malformed weather was accepted")
            } catch { XCTAssertFalse(error.localizedDescription.contains(body)) }
        }
    }

    func testHTTPAndOfflineFailuresAreGeneric() async throws {
        for status in [302, 400, 429, 500] {
            let (client, _) = fixture("{\"reason\":\"private provider diagnostics\"}", status: status)
            do {
                _ = try await client.searchCities("Sample City")
                XCTFail("HTTP error was accepted")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("private provider diagnostics"))
                XCTAssertFalse(error.localizedDescription.contains("Sample City"))
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineWeatherProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await WeatherClient(session: session).current(city: city())
            XCTFail("Offline request was accepted")
        } catch { XCTAssertFalse(error.localizedDescription.contains("34.25")) }
    }

    func testRejectsImplausibleTemperaturesAndStaleOrFutureProviderTimes() async throws {
        let now = Int(Date().timeIntervalSince1970)
        for (timestamp, temperature) in [(now, -101.0), (now, 71.0), (now - 7201, 10), (now + 901, 10)] {
            let (client, _) = fixture("""
                {"current_units":{"time":"unixtime","temperature_2m":"°C"},
                 "current":{"time":\(timestamp),"temperature_2m":\(temperature)}}
                """)
            do {
                _ = try await client.current(city: city())
                XCTFail("Unusable weather measurement was accepted")
            } catch {}
        }
    }

    func testCityValidationAlsoAppliesToDecodedSavedCities() throws {
        for (id, name, country, latitude, longitude) in [(0, "City", "Country", 10.0, 10.0),
            (1, " ", "Country", 10, 10), (1, "City", "", 10, 10), (1, "City", "Country", 91, 10),
            (1, "City", "Country", 10, -181), (1, "City", "Country", .nan, 10),
            (1, "City", "Country", 10, .infinity)] {
            XCTAssertThrowsError(try WeatherCity(id: id, name: name, region: nil, country: country,
                                                latitude: latitude, longitude: longitude))
        }
        for body in ["{\"id\":0,\"name\":\"City\",\"country\":\"Country\",\"latitude\":10,\"longitude\":10}",
                     "{\"id\":1,\"name\":\"City\",\"country\":\"Country\",\"latitude\":100,\"longitude\":10}",
                     "{\"id\":1,\"name\":\"City\",\"country\":\"\",\"latitude\":10,\"longitude\":10}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(WeatherCity.self, from: Data(body.utf8)))
        }
        let original = try city()
        XCTAssertEqual(try JSONDecoder().decode(WeatherCity.self, from: JSONEncoder().encode(original)), original)
        let noRegion = try WeatherCity(id: 303, name: "City", region: nil, country: "Country", latitude: 90, longitude: 180)
        XCTAssertEqual(noRegion.displayName, "City, Country")
    }

    func testInvalidSearchSchemaIsNotTreatedAsNoMatches() async throws {
        for body in ["{\"error\":true}", "{\"results\":{}}", "{\"results\":[{\"id\":1}]}"] {
            let (client, _) = fixture(body)
            do {
                _ = try await client.searchCities("Sample City")
                XCTFail("Malformed search was accepted")
            } catch {}
        }
    }
}
