import Foundation
import XCTest
@testable import Duika
@testable import HeaterCore

@MainActor
final class HeaterModelTests: XCTestCase {
    func testConnectionObserverReceivesReadFailureWhileNoWindowIsOpen() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let own = try heater(id: "owned-heater", host: "192.0.2.21"), replies = SearchReplies([[own], []])
        var connections = [Bool]()
        let model = HeaterModel(defaults: defaults, finder: { await replies.next() }, reader: { _ in throw HeaterError.timeout },
                                onConnection: { connections.append($0) })
        await model.discover()
        await model.refresh()
        XCTAssertEqual(connections, [true,false])
    }
    func testFirstRefreshFindsHeaterWithoutAnAddress() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let device = try heater(id: "owned-heater", host: "192.0.2.20")
        let model = HeaterModel(defaults: defaults, finder: { [device] })

        await model.refresh()

        XCTAssertTrue(model.online)
        XCTAssertEqual(model.host, device.host)
        XCTAssertEqual(model.snapshot?.deviceID, "owned-heater")
        XCTAssertEqual(defaults.string(forKey: "heaterHost"), device.host)
        XCTAssertEqual(defaults.string(forKey: "heaterDeviceID"), "owned-heater")
    }

    func testUnreachableSavedAddressAutomaticallySearchesAgain() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        defaults.set("no-longer-an-address", forKey: "heaterHost")
        defaults.set("owned-heater", forKey: "heaterDeviceID")
        let device = try heater(id: "owned-heater", host: "192.0.2.21")
        let model = HeaterModel(defaults: defaults, finder: { [device] })

        await model.refresh()

        XCTAssertTrue(model.online)
        XCTAssertEqual(model.host, device.host)
        XCTAssertEqual(defaults.string(forKey: "heaterHost"), device.host)
        XCTAssertNil(model.error)
    }

    func testDiscoverySelectsSavedIdentityAmongMultipleHeaters() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        defaults.set("owned-heater", forKey: "heaterDeviceID")
        let own = try heater(id: "owned-heater", host: "192.0.2.21")
        let other = try heater(id: "other-heater", host: "192.0.2.22")
        let model = HeaterModel(defaults: defaults, finder: { [other, own] })

        await model.discover()

        XCTAssertTrue(model.online)
        XCTAssertEqual(model.snapshot?.deviceID, "owned-heater")
        XCTAssertEqual(model.host, own.host)
    }

    func testDiscoveryNeverReplacesSavedIdentity() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        defaults.set("owned-heater", forKey: "heaterDeviceID")
        let other = try heater(id: "other-heater", host: "192.0.2.22")
        let model = HeaterModel(defaults: defaults, finder: { [other] })

        await model.discover()

        XCTAssertFalse(model.online)
        XCTAssertNil(model.snapshot)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(defaults.string(forKey: "heaterDeviceID"), "owned-heater")
        XCTAssertNil(defaults.string(forKey: "heaterHost"))
    }

    func testFailedSearchDisablesPreviouslyConnectedControls() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let own = try heater(id: "owned-heater", host: "192.0.2.21")
        let replies = SearchReplies([[own], []])
        let model = HeaterModel(defaults: defaults, finder: { await replies.next() })
        await model.discover()
        XCTAssertTrue(model.online)

        await model.discover()

        XCTAssertFalse(model.online)
        XCTAssertFalse(model.busy)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(defaults.string(forKey: "heaterDeviceID"), "owned-heater")
    }

    func testPollingStartsWithoutAnyWindow() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let device = try heater(id: "owned-heater", host: "192.0.2.21")
        var readings = 0
        let model = HeaterModel(defaults: defaults, finder: { [device] }, onReading: { _, _ in readings += 1 })
        defer { model.stop() }

        model.start()
        for _ in 0..<100 where readings == 0 { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertTrue(model.online)
        XCTAssertEqual(readings, 1)
    }

    func testAddressDraftDoesNotStopVerifiedReadingsOrChangeSavedHost() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let device = try heater(id: "owned-heater", host: "192.0.2.21")
        var readings = 0
        let model = HeaterModel(defaults: defaults, finder: { [device] }, reader: { _ in device.state },
                                onReading: { _, _ in readings += 1 })
        await model.discover()
        model.editingConnection = true
        model.host = "draft-address"

        await model.refresh()

        XCTAssertEqual(readings, 2)
        XCTAssertTrue(model.editingConnection)
        XCTAssertEqual(model.host, "draft-address")
        XCTAssertEqual(defaults.string(forKey: "heaterHost"), device.host)
    }

    func testUncertainTimerWarningSurvivesReadsReconnectAndAppRestartUntilObservedInactive() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let active = try timerHeater(timer: 2, remaining: 60)
        let model = HeaterModel(defaults: defaults, finder: { [active] }, reader: { _ in active.state },
            writer: { _, _ in throw HeaterError.timerUncertain("Power changed; check the device timer in Philips Air+.") })
        await model.discover()
        await model.send(.timer(hours: 1))
        XCTAssertTrue(model.timerWarning?.contains("Power changed") == true)
        XCTAssertEqual(defaults.object(forKey: "timerUncertain") as? Bool, true)
        await model.refresh()
        XCTAssertTrue(model.online)
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.timerWarning)
        await model.connect()
        XCTAssertNotNil(model.timerWarning)
        let restarted = HeaterModel(defaults: defaults, finder: { [active] }, reader: { _ in active.state })
        XCTAssertNotNil(restarted.timerWarning)
        await restarted.refresh()
        XCTAssertNotNil(restarted.timerWarning)

        let inactive = try timerHeater(timer: 0, remaining: 0)
        let cleared = HeaterModel(defaults: defaults, finder: { [inactive] }, reader: { _ in inactive.state })
        await cleared.refresh()
        XCTAssertNil(cleared.timerWarning)
        XCTAssertNil(HeaterModel(defaults: defaults).timerWarning)
    }

    func testConfirmedExplicitTimerCommandClearsAnUncertainWarning() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let active = try timerHeater(timer: 2, remaining: 60)
        let replies = TimerWrites(active.state)
        let model = HeaterModel(defaults: defaults, finder: { [active] }, reader: { _ in active.state },
                                writer: { _, _ in try await replies.next() })
        await model.discover()
        await model.send(.timer(hours: 1))
        XCTAssertNotNil(model.timerWarning)
        await model.refresh()
        await model.send(.timer(hours: 1))
        XCTAssertNil(model.timerWarning)
        XCTAssertNil(HeaterModel(defaults: defaults).timerWarning)
    }

    func testPrewriteTimerErrorDoesNotCreateAnUncertaintyWarning() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        let active = try timerHeater(timer: 2, remaining: 60)
        for failure in [HeaterError.invalid("Off timer requires power on."), .timeout, .rejected] {
            let model = HeaterModel(defaults: defaults, finder: { [active] }, writer: { _, _ in throw failure })
            await model.discover()
            await model.send(.timer(hours: 1))
            XCTAssertNotNil(model.error)
            XCTAssertNil(model.timerWarning)
            XCTAssertNil(HeaterModel(defaults: defaults).timerWarning)
        }
    }

    func testIncompleteInactiveTimerAndOtherSuccessfulCommandsDoNotClearWarning() async throws {
        let defaults = preferences()
        defer { defaults.removePersistentDomain(forName: defaultsSuite(defaults)) }
        defaults.set(true, forKey: "timerUncertain")
        for (timer, remaining): (Int?, Int?) in [(nil, nil), (0, nil), (0, 5)] {
            let state = try timerHeater(timer: timer, remaining: remaining)
            let model = HeaterModel(defaults: defaults, finder: { [state] }, reader: { _ in state.state },
                                    writer: { _, _ in state.state })
            await model.discover()
            await model.send(.temperature(22))
            XCTAssertNotNil(model.timerWarning)
            XCTAssertNotNil(HeaterModel(defaults: defaults).timerWarning)
        }
    }

    private func timerHeater(timer: Int?, remaining: Int?) throws -> DiscoveredHeater {
        var fields: [String: Any] = [
            "D01S05": "CX3120/01", "DeviceId": "owned-heater", "D03102": 1,
            "D0310C": 0, "D0310E": 22,
        ]
        fields["D03110"] = timer
        fields["D03211"] = remaining
        return DiscoveredHeater(host: "192.0.2.21", state: try HeaterSnapshot(reported: fields))
    }

    private func heater(id: String, host: String) throws -> DiscoveredHeater {
        DiscoveredHeater(host: host, state: try HeaterSnapshot(reported: [
            "D01S05": "CX3120/01", "DeviceId": id, "D03102": 0,
            "D0310C": 0, "D0310E": 22, "D03224": 213, "D0320F": 0,
        ]))
    }

    private func preferences() -> UserDefaults {
        let name = "DuikaTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.set(name, forKey: "testSuite")
        return defaults
    }

    private func defaultsSuite(_ defaults: UserDefaults) -> String {
        defaults.string(forKey: "testSuite")!
    }
}

private actor SearchReplies {
    var replies: [[DiscoveredHeater]]
    init(_ replies: [[DiscoveredHeater]]) { self.replies = replies }
    func next() -> [DiscoveredHeater] { replies.isEmpty ? [] : replies.removeFirst() }
}

private actor TimerWrites {
    private var first = true
    let state: HeaterSnapshot
    init(_ state: HeaterSnapshot) { self.state = state }
    func next() throws -> HeaterSnapshot {
        if first { first = false; throw HeaterError.timerUncertain("Check the timer in Philips Air+.") }
        return state
    }
}
