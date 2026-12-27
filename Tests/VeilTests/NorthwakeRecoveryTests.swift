#if os(macOS)
import os
import XCTest
@testable import Veil

final class NorthwakeRecoveryTests: XCTestCase {
    func testAnonymousRequestsUseShortDeadlinesAndNoSharedState() {
        let config = WakeProbe.configuration()
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertFalse(config.waitsForConnectivity)
        XCTAssertLessThanOrEqual(config.timeoutIntervalForResource, 4)
        XCTAssertTrue(WakeProbe.Endpoint.allCases.allSatisfy { $0.rawValue.hasPrefix("https://") })
    }

    func testCaptivePortalResponsesAreNotAReasonToRestart() async throws {
        let portal = Data("<html><body>Sign in</body></html>".utf8)
        XCTAssertEqual(WakeProbe.Endpoint.apple.classify(status: 200, body: portal), .inconclusive)
        XCTAssertEqual(WakeProbe.Endpoint.cloudflare.classify(status: 302, body: portal), .inconclusive)
        XCTAssertEqual(WakeProbe.Endpoint.cloudflare.classify(status: 204, body: Data()), .online)
        let success = Data("<HTML><BODY>Success</BODY></HTML>".utf8)
        XCTAssertEqual(WakeProbe.Endpoint.apple.classify(status: 200, body: success), .online)
        let probe = WakeProbe(request: { $0 == .apple ? .unreachable : .inconclusive })
        let outcome = try await probe.verify()
        XCTAssertEqual(outcome, .inconclusive)
    }

    func testOneReachableServiceSavesTheConnectionOnEitherRound() async throws {
        for successRound in 1...2 {
            let count = OSAllocatedUnfairLock(initialState: 0)
            let probe = WakeProbe(request: { endpoint in
                guard endpoint == .apple else { return .unreachable }
                let index = count.withLock { n in n += 1; return n }
                return index == successRound ? .online : .unreachable
            }, retryDelay: .zero)
            let outcome = try await probe.verify()
            XCTAssertEqual(outcome, .online)
            XCTAssertEqual(count.withLock { $0 }, successRound)
        }
    }

    @MainActor
    func testOptInAndActiveTunnelRequired() async throws {
        let subject = try await connected()
        defer { subject.disconnect() }
        XCTAssertFalse(subject.wakeDefaults.bool(forKey: ConnectionManager.verifyAfterWakeKey))
        subject.checkTunnelNow()
        XCTAssertNil(subject.wakeCheckTask)
        subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
        subject.mode = .systemProxy
        subject.checkTunnelNow()
        XCTAssertNil(subject.wakeCheckTask)
        subject.mode = .tun
        subject.isSleeping = true
        subject.checkTunnelNow()
        XCTAssertNil(subject.wakeCheckTask)
        subject.isSleeping = false
        subject.isNetworkSatisfied = false
        subject.checkTunnelNow()
        XCTAssertNil(subject.wakeCheckTask)
        subject.disconnect()
        subject.isNetworkSatisfied = true
        subject.checkTunnelNow()
        XCTAssertNil(subject.wakeCheckTask)
    }

    @MainActor
    func testOnlyWakeAndRealPathRestorationScheduleProbes() async throws {
        let subject = try await connected()
        defer { subject.disconnect() }
        subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
        // The first NWPath snapshot and repeated satisfied callbacks must
        // never generate traffic on launch.
        subject.handleNetworkChange(satisfied: false)
        subject.handleNetworkChange(satisfied: true)
        subject.handleNetworkChange(satisfied: true)
        XCTAssertNil(subject.wakeCheckTask)
        subject.handleNetworkChange(satisfied: false)
        subject.handleNetworkChange(satisfied: true)
        let restored = try XCTUnwrap(subject.wakeCheckTask)
        subject.handleWillSleep()
        XCTAssertTrue(restored.isCancelled)
        subject.handleNetworkChange(satisfied: false)
        subject.handleDidWake()
        XCTAssertNil(subject.wakeCheckTask)
        subject.handleNetworkChange(satisfied: true)
        XCTAssertEqual(subject.wakeCheckStatus, .checking)
        subject.handleWillSleep()
        subject.handleDidWake()
        let awake = try XCTUnwrap(subject.wakeCheckTask)
        subject.disconnect()
        XCTAssertTrue(awake.isCancelled)
        XCTAssertNil(subject.wakeCheckTask)
    }

    @MainActor
    func testServerChangeInvalidatesDelayedResult() async throws {
        let subject = try await connected()
        defer { subject.disconnect() }
        subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
        subject.checkTunnelNow()
        let original = try XCTUnwrap(subject.wakeCheckTask)
        var another = ProxyConfig(name: "Next", proto: .trojan, address: "127.0.0.1", port: 444)
        another.password = "sample"
        subject.connect(to: another)
        XCTAssertTrue(original.isCancelled)
        await original.value
        try await waitForConnection(subject)
        XCTAssertEqual(subject.activeServerID, another.id)
        XCTAssertEqual(subject.wakeCheckStatus, .idle)
    }

    @MainActor
    func testFullFailureChecksBothEndpointsTwiceAndRestartsOnlyOnce() async throws {
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let subject = try await connected(starts: starts)
        defer { subject.disconnect() }
        let calls = OSAllocatedUnfairLock(initialState: [WakeProbe.Endpoint]())
        subject.wakeProbe = WakeProbe(request: { endpoint in
            calls.withLock { $0.append(endpoint) }
            return .unreachable
        }, retryDelay: .zero)
        subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
        let original = subject.activeServerID
        subject.checkTunnelNow()
        let task = try XCTUnwrap(subject.wakeCheckTask)
        subject.checkTunnelNow()
        await task.value
        try await waitForConnection(subject)
        XCTAssertEqual(starts.withLock { $0 }, 2)
        XCTAssertEqual(subject.activeServerID, original)
        for endpoint in WakeProbe.Endpoint.allCases {
            XCTAssertEqual(calls.withLock { $0.filter { $0 == endpoint }.count }, 2)
            XCTAssertFalse(subject.lifecycleEvents.joined().contains(endpoint.rawValue))
        }
        XCTAssertNotNil(subject.wakeCheckedAt)
        XCTAssertNil(subject.wakeCheckTask)
    }

    @MainActor
    func testDisconnectAndOptOutCancelOutstandingChecks() async throws {
        for disconnect in [true, false] {
            let starts = OSAllocatedUnfairLock(initialState: 0)
            let subject = try await connected(starts: starts)
            defer { subject.disconnect() }
            subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
            subject.wakeProbe = WakeProbe(request: { _ in .unreachable }, retryDelay: .milliseconds(100))
            subject.checkTunnelNow()
            let task = try XCTUnwrap(subject.wakeCheckTask)
            if disconnect {
                subject.disconnect()
            } else {
                subject.wakeDefaults.set(false, forKey: ConnectionManager.verifyAfterWakeKey)
            }
            await task.value
            XCTAssertEqual(subject.wakeCheckStatus, .idle)
            XCTAssertNil(subject.wakeCheckedAt)
            XCTAssertEqual(starts.withLock { $0 }, 1)
        }
    }

    func testPhysicalHandoffRecognizesIPv6AndIgnoresTunnelAndLeaseOrder() {
        let values: [String: Any] = [
            "State:/Network/Global/IPv4": ["PrimaryInterface": "utun3"],
            "State:/Network/Global/IPv6": ["PrimaryInterface": "en7"],
            "State:/Network/Interface/en7/IPv6": ["Addresses": ["fe80::a", "2001:DB8::9", "2001:db8::9"]],
            "State:/Network/Interface/en7/IPv4": ["Addresses": ["169.254.1.1", "192.0.2.1"]],
            "State:/Network/Interface/utun3/IPv4": ["Addresses": ["198.51.100.1"]]
        ]
        XCTAssertEqual(PhysicalInterface.physicalPrimary(in: values), "en7")
        XCTAssertEqual(PhysicalInterface.addresses(for: "en7", in: values), ["192.0.2.1", "2001:db8::9"])
        XCTAssertTrue(PhysicalInterface.addresses(for: "utun3", in: values).isEmpty)
    }

    @MainActor
    func testWakeWaitsForLateWiFiThenRefreshesOnlyOnceBeforeProbing() async throws {
        let subject = try await connected()
        defer { subject.disconnect() }
        var snapshot = subject.networkSnapshot()
        snapshot.device = nil
        var waits = 0
        var refreshes = 0
        let didRefresh = OSAllocatedUnfairLock(initialState: false)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        subject.networkSnapshot = { snapshot }
        subject.recoveryWait = { delay in
            if delay == .seconds(2) { snapshot.device = "en1" }
            waits += 1
            await Task.yield()
        }
        subject.refreshNetwork = { [weak subject] _ in
            XCTAssertEqual(snapshot.device, "en1")
            refreshes += 1
            for _ in 0..<32 { subject?.handleNetworkChange(satisfied: true) }
            await Task.yield()
            didRefresh.withLock { $0 = true }
            return true
        }
        subject.wakeProbe = WakeProbe(request: { _ in
            XCTAssertTrue(didRefresh.withLock { $0 })
            probes.withLock { $0 += 1 }
            return .online
        })
        subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
        subject.handleWillSleep()
        subject.handleDidWake()
        let wake = try XCTUnwrap(subject.wakeCheckTask)
        await wake.value
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(probes.withLock { $0 }, 2)
        XCTAssertGreaterThanOrEqual(waits, 4)
        XCTAssertEqual(subject.lastNetwork, snapshot)
        XCTAssertEqual(subject.wakeCheckStatus, .online)
        subject.handleNetworkChange(satisfied: true)
        await subject.networkRecoveryTask?.value
        XCTAssertEqual(refreshes, 1)
        XCTAssertNil(subject.networkRecoveryTask)
    }

    @MainActor
    func testNoPhysicalRouteBoundsRetriesAndWaitsForNextEventWithoutSendingProbes() async throws {
        let subject = try await connected()
        defer { subject.disconnect() }
        var snapshot = subject.networkSnapshot()
        snapshot.device = nil
        var waits: [Duration] = []
        var refreshes = 0
        let probes = OSAllocatedUnfairLock(initialState: 0)
        subject.networkSnapshot = { snapshot }
        subject.recoveryWait = { waits.append($0) }
        subject.refreshNetwork = { _ in refreshes += 1; return true }
        subject.wakeProbe = WakeProbe(request: { _ in
            probes.withLock { $0 += 1 }
            return .online
        })
        subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
        subject.handleWillSleep()
        subject.handleDidWake()
        let wake = try XCTUnwrap(subject.wakeCheckTask)
        await wake.value
        XCTAssertEqual(refreshes, 0)
        XCTAssertEqual(probes.withLock { $0 }, 0)
        XCTAssertEqual(waits.count, 6)
        XCTAssertNil(subject.lastNetwork)
        XCTAssertEqual(subject.wakeCheckStatus, .inconclusive)
        XCTAssertNil(subject.networkRecoveryTask)
        snapshot.device = "en2"
        subject.scheduleNetworkRefresh()
        await subject.networkRecoveryTask?.value
        await subject.wakeCheckTask?.value
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(probes.withLock { $0 }, 2)
        XCTAssertEqual(subject.wakeCheckStatus, .online)
        XCTAssertEqual(subject.lastNetwork, snapshot)
    }

    @MainActor
    func testLostPathInvalidatesInFlightRefreshAndCannotStartAnOldReconnect() async throws {
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let subject = try await connected(starts: starts)
        defer { subject.disconnect() }
        subject.recoveryWait = { _ in }
        var attempts = 0
        subject.refreshNetwork = { [weak subject] _ in
            attempts += 1
            if attempts == 1 {
                subject?.handleNetworkChange(satisfied: false)
                subject?.handleNetworkChange(satisfied: true)
                await Task.yield()
                return false
            }
            return true
        }
        subject.scheduleNetworkRefresh(force: true)
        let first = try XCTUnwrap(subject.networkRecoveryTask)
        await first.value
        await subject.networkRecoveryTask?.value
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(starts.withLock { $0 }, 1)
        XCTAssertEqual(subject.lastNetwork, subject.networkSnapshot())
    }

    @MainActor
    func testChangedLeaseDiscardsStaleRefreshFailureAndStaleSuccess() async throws {
        for firstSucceeded in [true, false] {
            let starts = OSAllocatedUnfairLock(initialState: 0)
            let subject = try await connected(starts: starts)
            defer { subject.disconnect() }
            subject.recoveryWait = { _ in }
            var snapshot = subject.networkSnapshot()
            subject.networkSnapshot = { snapshot }
            var attempts = 0
            subject.refreshNetwork = { [weak subject] _ in
                attempts += 1
                if attempts == 1 {
                    snapshot.addresses = ["192.0.2.2"]
                    subject?.scheduleNetworkRefresh()
                    return firstSucceeded
                }
                return true
            }
            snapshot.addresses = ["192.0.2.1"]
            subject.scheduleNetworkRefresh()
            await subject.networkRecoveryTask?.value
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(subject.lastNetwork, snapshot)
            XCTAssertEqual(starts.withLock { $0 }, 1)
            XCTAssertFalse(subject.lifecycleEvents.joined().contains("192.0.2."))
        }
    }

    @MainActor
    func testRefreshRetriesBeforeRestartAndRespectsAutoReconnect() async throws {
        for secondSucceeded in [true, false] {
            for automatic in [true, false] {
                let starts = OSAllocatedUnfairLock(initialState: 0)
                let subject = try await connected(starts: starts)
                defer { subject.disconnect() }
                let server = subject.activeServerID
                subject.autoReconnect = automatic
                subject.recoveryWait = { _ in }
                var attempts = 0
                subject.refreshNetwork = { _ in attempts += 1; return attempts > 1 && secondSucceeded }
                subject.scheduleNetworkRefresh(force: true)
                await subject.networkRecoveryTask?.value
                try await waitForConnection(subject)
                XCTAssertEqual(attempts, 2)
                XCTAssertEqual(starts.withLock { $0 }, automatic && !secondSucceeded ? 2 : 1)
                XCTAssertEqual(subject.activeServerID, server)
                XCTAssertEqual(subject.lastNetwork != nil, automatic || secondSucceeded)
            }
        }
    }

    @MainActor
    func testManualDisconnectWhileLocalRefreshFailsWins() async throws {
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let subject = try await connected(starts: starts)
        subject.recoveryWait = { _ in }
        subject.refreshNetwork = { [weak subject] _ in
            subject?.disconnect()
            return false
        }
        subject.scheduleNetworkRefresh(force: true)
        await subject.networkRecoveryTask?.value
        XCTAssertEqual(subject.state, .disconnected)
        XCTAssertNil(subject.networkRecoveryTask)
        XCTAssertNil(subject.lastNetwork)
        XCTAssertEqual(starts.withLock { $0 }, 1)
    }

    @MainActor
    func testFailureOnOldNetworkDoesNotRestartNewPath() async throws {
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let subject = try await connected(starts: starts)
        defer { subject.disconnect() }
        subject.recoveryWait = { _ in }
        let snapshot = OSAllocatedUnfairLock(initialState: subject.networkSnapshot())
        subject.networkSnapshot = { snapshot.withLock { $0 } }
        let requests = OSAllocatedUnfairLock(initialState: 0)
        subject.wakeProbe = WakeProbe(request: { _ in
            let count = requests.withLock { n in n += 1; return n }
            if count == 2 { snapshot.withLock { $0.device = "en1" } }
            return count > 4 ? .online : .unreachable
        }, retryDelay: .zero)
        subject.wakeDefaults.set(true, forKey: ConnectionManager.verifyAfterWakeKey)
        subject.checkTunnelNow()
        await subject.wakeCheckTask?.value
        XCTAssertEqual(starts.withLock { $0 }, 1)
        XCTAssertEqual(requests.withLock { $0 }, 6)
        XCTAssertEqual(subject.lastNetwork?.device, "en1")
        XCTAssertEqual(subject.wakeCheckStatus, .online)
    }

    @MainActor
    func testUnavailableRuleTargetKeepsRunningProfileEvenForHotSwitchOrForcedRestart() async throws {
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let subject = try await connected(starts: starts)
        defer { subject.disconnect() }
        let main = try XCTUnwrap(subject.activeServer)
        let other = ProxyConfig(name: "Other", proto: .http, address: "private.test", port: 443)
        subject.allServers = [main, other]
        subject.settings.customRules = [RoutingRule(target: .server(other.id), domains: ["private.test"])]
        subject.connect(to: main, forceTransportRefresh: true)
        try await waitForConnection(subject)
        let attempt = subject.connectionAttempt
        let control = subject.controlClient
        let routing = subject.appliedRouting
        let since = subject.connectedSince
        subject.allServers = [main]
        XCTAssertFalse(subject.hasUnappliedRouting(subject.settings))
        subject.connect(to: main)
        XCTAssertNotNil(subject.configurationIssue)
        subject.reconnect(forceTransportRefresh: true)
        XCTAssertTrue(subject.tunActive)
        XCTAssertFalse(subject.isReconnecting)
        XCTAssertEqual(subject.activeServerID, main.id)
        XCTAssertEqual(subject.controlClient, control)
        XCTAssertEqual(subject.connectionAttempt, attempt)
        XCTAssertEqual(subject.appliedRouting, routing)
        XCTAssertEqual(subject.connectedSince, since)
        XCTAssertEqual(starts.withLock { $0 }, 2)
        XCTAssertFalse(subject.configurationIssue?.contains("private.test") ?? true)
        subject.settings.customRules.removeAll()
        subject.connect(to: main, forceTransportRefresh: true)
        try await waitForConnection(subject)
        XCTAssertNil(subject.configurationIssue)
        XCTAssertEqual(starts.withLock { $0 }, 3)
    }

    @MainActor
    func testReconciledIDDoesNotReuseAnOldAddressInTheLiveSelector() async throws {
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let subject = try await connected(starts: starts)
        defer { subject.disconnect() }
        var server = try XCTUnwrap(subject.activeServer)
        subject.allServers = [server]
        subject.connect(to: server, forceTransportRefresh: true)
        try await waitForConnection(subject)
        server.address = "changed.invalid"
        subject.allServers = [server]
        subject.connect(to: server)
        XCTAssertEqual(subject.state, .connecting)
        try await waitForConnection(subject)
        XCTAssertEqual(subject.activeServer?.address, server.address)
        XCTAssertEqual(starts.withLock { $0 }, 3)
    }

    @MainActor
    private func connected(starts: OSAllocatedUnfairLock<Int> = .init(initialState: 0))
        async throws -> ConnectionManager {
        let manager = ConnectionManager(nativeCore: .init(
            start: { _, _ in starts.withLock { $0 += 1 } },
            stop: {}, snapshot: { _ in nil }
        ), monitorNetwork: false)
        manager.networkSnapshot = { .init(device: "en0", gateways: [], dns: .init(services: [], resolvers: [])) }
        manager.refreshNetwork = { _ in true }
        manager.wakeDefaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        manager.wakeProbe = WakeProbe(request: { _ in .inconclusive })
        manager.mode = .tun
        var server = ProxyConfig(name: "Test", proto: .trojan, address: "127.0.0.1", port: 443)
        server.password = "sample"
        manager.connect(to: server)
        try await waitForConnection(manager)
        XCTAssertNil(manager.wakeCheckTask)
        return manager
    }

    @MainActor
    private func waitForConnection(_ subject: ConnectionManager) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while subject.state == .connecting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(subject.tunActive)
    }
}
#endif

final class NorthwakeStartupTests: XCTestCase {
    func testPinSurvivesManualSelection() {
        let pinned = UUID()
        let other = UUID()
        XCTAssertEqual(NorthwakeStartup.target(enabled: true, selection: other, pin: pinned.uuidString), pinned)
        XCTAssertEqual(NorthwakeStartup.target(enabled: true, selection: other, pin: ""), other)
        XCTAssertNil(NorthwakeStartup.target(enabled: false, selection: other, pin: pinned.uuidString))
        XCTAssertNil(NorthwakeStartup.target(enabled: true, selection: other, pin: "invalid"))
    }

    private let pin = UUID()
    private let selection = UUID()
    private let attempt = UUID()

    private func request(enabled: Bool = true, selection: UUID? = nil, pin: String? = nil,
                         mode: TunnelMode = .tun, attempt: UUID? = nil) -> NorthwakeStartup {
        NorthwakeStartup(enabled: enabled, selection: selection ?? self.selection,
                         pin: pin ?? self.pin.uuidString, mode: mode, attempt: attempt ?? self.attempt)
    }

    private func presentation(_ startup: NorthwakeStartup, servers: Set<UUID>,
                              startHidden: Bool = true, showIcon: Bool = true,
                              pendingLink: Bool = false) -> (available: Bool, hidden: Bool) {
        startup.presentation(startHidden: startHidden, showMenuBarIcon: showIcon,
                             hasPendingDeepLink: pendingLink, serverExists: servers.contains)
    }

    func testMenuBarLaunchRequiresOptInAndVisibleIconAndDefersToLinks() {
        for start in [request(enabled: false), request()] {
            let servers: Set<UUID> = [selection, pin]
            XCTAssertTrue(presentation(start, servers: servers).hidden)
            XCTAssertFalse(presentation(start, servers: servers, startHidden: false).hidden)
            XCTAssertFalse(presentation(start, servers: servers, showIcon: false).hidden)
            let link = presentation(start, servers: servers, pendingLink: true)
            XCTAssertFalse(link.hidden)
            XCTAssertTrue(link.available, "Showing a link must not mark the startup target unavailable")
        }
    }

    func testOrdinaryLaunchNeedsSelectionAndIgnoresPin() {
        let start = request(enabled: false)
        XCTAssertTrue(presentation(start, servers: [selection]).hidden)
        XCTAssertFalse(presentation(start, servers: [pin]).hidden)
        XCTAssertFalse(presentation(start, servers: []).hidden)
    }

    func testAutoConnectUsesOnlyItsTargetForMenuBarLaunch() {
        XCTAssertTrue(presentation(request(), servers: [pin]).hidden)
        XCTAssertTrue(presentation(request(pin: ""), servers: [selection]).hidden)
        XCTAssertFalse(presentation(request(pin: ""), servers: [pin]).hidden)
        for start in [request(), request(pin: "malformed")] {
            let result = presentation(start, servers: [selection])
            XCTAssertFalse(result.hidden)
            XCTAssertFalse(result.available)
            XCTAssertEqual(start.action(current: start, state: .disconnected, available: result.available,
                                        pathObserved: true, reachable: true, expired: false), .missing)
        }
    }

    func testOnlyAnEnabledPinCanStartHiddenWithoutSelection() {
        for enabled in [false, true] {
            let start = NorthwakeStartup(enabled: enabled, selection: nil, pin: pin.uuidString,
                                         mode: .tun, attempt: attempt)
            XCTAssertEqual(presentation(start, servers: [pin]).hidden, enabled)
        }
    }

    func testWaitsForFirstRealPathAndUsesOnlyThePinnedServer() {
        let start = request()
        // Before the first NWPath callback the manager's optimistic default is true.
        XCTAssertEqual(start.action(current: start, state: .disconnected, available: true, pathObserved: false,
                                    reachable: true, expired: false), .wait)
        XCTAssertEqual(start.action(current: start, state: .disconnected, available: true, pathObserved: true,
                                    reachable: false, expired: false), .wait)
        XCTAssertEqual(start.action(current: start, state: .disconnected, available: true, pathObserved: true,
                                    reachable: true, expired: false), .connect(pin))
        XCTAssertEqual(start.action(current: start, state: .disconnected, available: true, pathObserved: true,
                                    reachable: false, expired: true), .timeout)
    }

    func testNoDelayedConnectAfterManualActionOrSettingsChange() {
        let start = request()
        for changed in [request(attempt: UUID()), request(selection: UUID()), request(pin: ""),
                        request(pin: UUID().uuidString), request(enabled: false), request(mode: .systemProxy)] {
            XCTAssertEqual(start.action(current: changed, state: .disconnected, available: true, pathObserved: true,
                                        reachable: true, expired: false), .cancel)
        }
        for state in [ConnectionState.connecting, .connected, .failed("manual")] {
            XCTAssertEqual(start.action(current: start, state: state, available: true, pathObserved: true,
                                        reachable: true, expired: false), .cancel)
        }
    }

    func testDeletedPinDoesNotFallBackToExistingSelection() {
        let start = request()
        XCTAssertEqual(start.action(current: start, state: .disconnected, available: false, pathObserved: true,
                                    reachable: true, expired: false), .missing)
    }

    func testInvalidPinNeverFallsBackToSelectionOrWaitsForNetwork() {
        let start = request(pin: "malformed")
        XCTAssertEqual(start.action(current: start, state: .disconnected, available: true, pathObserved: false,
                                    reachable: false, expired: false), .missing)
    }
}

final class NorthwakeIsolationTests: XCTestCase {
    func testDiagnosticDoesNotRepeatRejectedCredential() {
        let marker = "sensitive-fixture"
        for error in [LinkParseError.malformed(marker), .unsupportedScheme(marker)] {
            XCTAssertFalse(error.localizedDescription.contains(marker))
        }
    }

    func testSubscriptionTokenPreservedAcrossSupportedSchemes() {
        let fixture = "https://example.org/a%2Fb?key=one%26two"
        for scheme in ["northwake", "veil"] {
            XCTAssertEqual(AddInputClassifier.subscriptionFromDeepLink(scheme + "://add/" + fixture), fixture)
        }
    }

    func testSeparateDefaultPortsAndUpdateSource() {
        XCTAssertEqual(AppSettings().socksPort, 11808)
        XCTAssertEqual(AppSettings().httpPort, 11809)
        XCTAssertEqual(UpdateChecker.repository, "eg5or/northwake-macos")
    }
}
