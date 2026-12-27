#if os(macOS)
import VeilHelperKit
import XCTest
@testable import Veil

/// Exercise the launch decisions and the helper's input entirely in memory.
/// Do not construct the app, read login preferences or start a transport.
@MainActor
final class NorthwakeLoginTests: XCTestCase {
    func testMenuOnlyLoginRestoresTUNForTheSavedOrPinnedIDDespiteDuplicateNames() throws {
        let selected = ProxyConfig(name: "Same", proto: .http, address: "selected.invalid", port: 443)
        let pinned = ProxyConfig(name: "Same", proto: .http, address: "pinned.invalid", port: 443)
        let servers = [pinned, selected]
        var saved = AppSettings()
        saved.launchAtLogin = true
        saved.autoConnectOnLaunch = true
        saved.hideDockIcon = true
        saved.showMenuBarIcon = false // Inconsistent old settings must leave an accessible menu.
        saved.lastSelectedServerID = selected.id
        saved.mode = .tun
        saved.tunnelMTU = 1380

        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(saved))
        XCTAssertTrue(restored.launchAtLogin)
        XCTAssertTrue(restored.hideDockIcon)
        XCTAssertTrue(restored.showMenuBarIcon)
        XCTAssertEqual(restored.lastSelectedServerID, selected.id)

        for (pin, expected) in [("", selected), (pinned.id.uuidString, pinned)] {
            let startup = NorthwakeStartup(enabled: restored.autoConnectOnLaunch,
                                           selection: restored.lastSelectedServerID, pin: pin,
                                           mode: restored.mode, attempt: UUID())
            let ids = Set(servers.map(\.id))
            let launch = startup.presentation(startHidden: true, showMenuBarIcon: restored.showMenuBarIcon,
                                              hasPendingDeepLink: false, serverExists: ids.contains)
            XCTAssertTrue(launch.hidden)
            let action = startup.action(current: startup, state: .disconnected, available: launch.available,
                                        pathObserved: true, reachable: true, expired: false,
                                        serverExists: ids.contains)
            guard case .connect(let id) = action else { return XCTFail("No login target") }
            let server = try XCTUnwrap(servers.first { $0.id == id })
            let data = try VeilCoreProfileBuilder.jsonData(
                active: server, allServers: servers, settings: restored, ports: InboundPorts(),
                includeTun: startup.mode == .tun, controlPort: 0, controlSecret: "")
            let checked = try CoreConfigGuard.sanitize(data)
            let config = try XCTUnwrap(JSONSerialization.jsonObject(with: checked) as? [String: Any])
            let tun = try XCTUnwrap(config["tun"] as? [String: Any])
            XCTAssertEqual(tun["enabled"] as? Bool, true)
            XCTAssertEqual(tun["mtu"] as? Int, 1380)
            let active = try XCTUnwrap(config["active"] as? String)
            XCTAssertEqual(active, ProfileTags.server(expected.id))
            let profiles = try XCTUnwrap(config["profiles"] as? [String: Any])
            XCTAssertEqual(profiles[active] as? NSDictionary,
                           VeilCoreProfileBuilder.singleProfileObject(for: expected) as NSDictionary)
        }
    }

    private func manager() throws -> ConnectionManager {
        let connection = ConnectionManager(nativeCore: .init(
            start: { _, _ in XCTFail("A pending login started the transport") },
            stop: { XCTFail("No transport was started") }, snapshot: { _ in nil }
        ), monitorNetwork: false)
        connection.wakeDefaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        connection.wakeProbe = WakeProbe(request: { _ in
            XCTFail("A pending login must not generate a probe")
            return .inconclusive
        })
        connection.mode = .tun
        return connection
    }

    func testPathArrivingDuringSleepCannotStartLoginPastTheDeadline() throws {
        let connection = try manager()
        let id = UUID()
        let startup = NorthwakeStartup(enabled: true, selection: id, pin: "",
                                       mode: .tun, attempt: connection.connectionAttempt)
        connection.pendingStartupAttempt = startup.attempt
        func step(expired: Bool) -> NorthwakeStartup.Action {
            startup.action(current: startup, state: connection.state, available: true,
                           pathObserved: connection.observedInitialPath,
                           reachable: connection.isNetworkSatisfied && !connection.isSleeping,
                           expired: expired)
        }
        connection.handleNetworkChange(satisfied: false)
        connection.handleWillSleep()
        connection.handleNetworkChange(satisfied: true)
        XCTAssertEqual(step(expired: false), .wait)
        connection.handleDidWake()
        XCTAssertTrue(connection.waitingForAutoConnect)
        XCTAssertEqual(step(expired: false), .connect(id))
        XCTAssertEqual(step(expired: true), .timeout)
        XCTAssertNil(connection.networkRecoveryTask)
        XCTAssertNil(connection.wakeCheckTask)
    }

    func testStopDuringLoginCleanupWinsOverLateWiFiAndWake() async throws {
        let connection = try manager()
        let id = UUID()
        func request() -> NorthwakeStartup {
            NorthwakeStartup(enabled: true, selection: id, pin: "",
                             mode: connection.mode, attempt: connection.connectionAttempt)
        }
        let startup = request()
        connection.handleNetworkChange(satisfied: false)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            startup.beginPrimary(connection: connection, cleanup: { [] }) { errors in
                XCTAssertTrue(errors.isEmpty)
                done.resume()
            } enableCommands: {
                // A stop can arrive synchronously before cleanup returns to Main.
                XCTAssertTrue(connection.waitingForAutoConnect)
                connection.disconnect()
            }
        }
        connection.handleWillSleep()
        connection.handleDidWake()
        connection.handleNetworkChange(satisfied: true)
        XCTAssertTrue(connection.isNetworkSatisfied)
        XCTAssertNil(connection.pendingStartupAttempt)
        XCTAssertEqual(connection.state, .disconnected)
        XCTAssertEqual(startup.action(current: request(), state: connection.state, available: true,
                                      pathObserved: connection.observedInitialPath, reachable: true,
                                      expired: false), .cancel)
        XCTAssertNil(connection.watchdogTask)
        XCTAssertNil(connection.networkRecoveryTask)
        XCTAssertNil(connection.wakeCheckTask)
    }
}
#endif
