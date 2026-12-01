import Darwin
import Foundation
import SQLite3

public struct RoomReading: Sendable, Identifiable {
    public let date: Date
    public let deviceID: String
    public let room: Double?
    public let target: Double?
    public let heating: Int?
    public let mode: HeaterMode?
    public let isOn: Bool
    public var id: String { "\(deviceID):\(date.timeIntervalSince1970)" }

    public init(date: Date, deviceID: String, room: Double?, target: Double?, heating: Int?, mode: HeaterMode?, isOn: Bool) {
        self.date = date
        self.deviceID = deviceID
        self.room = room
        self.target = target
        self.heating = heating
        self.mode = mode
        self.isOn = isOn
    }
}

public struct OutdoorReading: Sendable, Identifiable {
    public let date: Date
    public let cityID: Int
    public let temperature: Double
    public var id: String { "\(cityID):\(date.timeIntervalSince1970)" }

    public init(date: Date, cityID: Int, temperature: Double) {
        self.date = date
        self.cityID = cityID
        self.temperature = temperature
    }
}

public enum HistoryRange: Int, CaseIterable, Identifiable, Sendable {
    case threeHours = 3, twelveHours = 12, day = 24, threeDays = 72, week = 168
    public var id: Int { rawValue }
    public var seconds: TimeInterval { Double(rawValue) * 3600 }
    public var title: String {
        switch self {
        case .threeHours: "3 години"
        case .twelveHours: "12 годин"
        case .day: "24 години"
        case .threeDays: "3 дні"
        case .week: "7 днів"
        }
    }
}

public struct TemperatureHistory: Sendable {
    private let url: URL

    public init(url: URL) throws {
        guard url.isFileURL, !url.path.contains("\0") else { throw Self.invalidData }
        self.url = url
        do {
            let directory = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            let descriptor = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw Self.unavailable }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  fchmod(descriptor, 0o600) == 0 else { throw Self.unavailable }
            try withDatabase { database in
                let schema = """
                CREATE TABLE IF NOT EXISTS room_readings (
                    device_id TEXT NOT NULL, timestamp REAL NOT NULL,
                    room REAL, target REAL, heating INTEGER, mode INTEGER, is_on INTEGER NOT NULL,
                    PRIMARY KEY (device_id, timestamp)
                );
                CREATE TABLE IF NOT EXISTS outdoor_readings (
                    city_id INTEGER NOT NULL, timestamp REAL NOT NULL, temperature REAL NOT NULL,
                    PRIMARY KEY (city_id, timestamp)
                );
                """
                guard sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK else { throw Self.unavailable }
            }
        } catch { throw Self.unavailable }
    }

    public func record(_ reading: RoomReading) throws {
        guard Self.validDevice(reading.deviceID), reading.date.timeIntervalSince1970.isFinite,
              reading.room?.isFinite != false, reading.target?.isFinite != false else { throw Self.invalidData }
        try withStatement("""
            INSERT INTO room_readings (device_id, timestamp, room, target, heating, mode, is_on)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (device_id, timestamp) DO UPDATE SET
                room=excluded.room, target=excluded.target, heating=excluded.heating,
                mode=excluded.mode, is_on=excluded.is_on
            """, values: [.text(reading.deviceID), .real(reading.date.timeIntervalSince1970),
                          .real(reading.room), .real(reading.target), .integer(reading.heating),
                          .integer(reading.mode?.rawValue), .integer(reading.isOn ? 1 : 0)]) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.unavailable }
        }
    }

    public func record(_ reading: OutdoorReading) throws {
        guard reading.cityID > 0, reading.date.timeIntervalSince1970.isFinite,
              reading.temperature.isFinite else { throw Self.invalidData }
        try withStatement("""
            INSERT INTO outdoor_readings (city_id, timestamp, temperature) VALUES (?, ?, ?)
            ON CONFLICT (city_id, timestamp) DO UPDATE SET temperature=excluded.temperature
            """, values: [.integer(reading.cityID), .real(reading.date.timeIntervalSince1970),
                          .real(reading.temperature)]) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.unavailable }
        }
    }

    public func room(deviceID: String, since: Date, until: Date) throws -> [RoomReading] {
        guard Self.validDevice(deviceID) else { throw Self.invalidData }
        try Self.validateRange(since, until)
        return try withStatement("""
            SELECT timestamp, room, target, heating, mode, is_on FROM room_readings
            WHERE device_id=? AND timestamp>=? AND timestamp<=? ORDER BY timestamp
            """, values: [.text(deviceID), .real(since.timeIntervalSince1970), .real(until.timeIntervalSince1970)]) { statement in
            var readings = [RoomReading]()
            while try Self.next(statement) {
                func real(_ index: Int32) -> Double? {
                    sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
                }
                func integer(_ index: Int32) -> Int? {
                    sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, index))
                }
                readings.append(RoomReading(date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                    deviceID: deviceID, room: real(1), target: real(2), heating: integer(3),
                    mode: integer(4).flatMap(HeaterMode.init(rawValue:)), isOn: sqlite3_column_int(statement, 5) != 0))
            }
            return readings
        }
    }

    public func outdoor(cityID: Int, since: Date, until: Date) throws -> [OutdoorReading] {
        guard cityID > 0 else { throw Self.invalidData }
        try Self.validateRange(since, until)
        return try withStatement("""
            SELECT timestamp, temperature FROM outdoor_readings
            WHERE city_id=? AND timestamp>=? AND timestamp<=? ORDER BY timestamp
            """, values: [.integer(cityID), .real(since.timeIntervalSince1970), .real(until.timeIntervalSince1970)]) { statement in
            var readings = [OutdoorReading]()
            while try Self.next(statement) {
                readings.append(OutdoorReading(date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                    cityID: cityID, temperature: sqlite3_column_double(statement, 1)))
            }
            return readings
        }
    }

    private static var unavailable: HeaterError { .invalid("Не вдалося відкрити або зберегти історію температури.") }
    private static var invalidData: HeaterError { .invalid("Некоректні дані історії температури.") }

    private static func validDevice(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !value.contains("\0")
    }

    private static func validateRange(_ since: Date, _ until: Date) throws {
        guard since.timeIntervalSince1970.isFinite, until.timeIntervalSince1970.isFinite,
              since <= until else { throw invalidData }
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Self.unavailable }
        var database: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        defer { if let database { sqlite3_close(database) } }
        guard result == SQLITE_OK, let database,
              sqlite3_busy_timeout(database, 5000) == SQLITE_OK else { throw Self.unavailable }
        return try body(database)
    }

    private enum Value {
        case text(String), real(Double?), integer(Int?)
    }

    private func withStatement<T>(_ sql: String, values: [Value], body: (OpaquePointer) throws -> T) throws -> T {
        try withDatabase { database in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Self.unavailable
            }
            defer { sqlite3_finalize(statement) }
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let result: Int32
                switch value {
                case .text(let text):
                    result = sqlite3_bind_text(statement, index, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                case .real(let number?): result = sqlite3_bind_double(statement, index, number)
                case .integer(let number?): result = sqlite3_bind_int64(statement, index, Int64(number))
                case .real(nil), .integer(nil): result = sqlite3_bind_null(statement, index)
                }
                guard result == SQLITE_OK else { throw Self.unavailable }
            }
            return try body(statement)
        }
    }

    private static func next(_ statement: OpaquePointer) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw unavailable
        }
    }
}
