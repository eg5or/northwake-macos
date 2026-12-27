#if os(macOS)
import os
import XCTest
@testable import Veil

/// No privileged helper, system proxy, real subscription, or external request.
@MainActor
final class NorthwakeSwitchTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let a = ProxyConfig(name: "Same", proto: .http, address: "a.invalid", port: 443)
        let b = ProxyConfig(name: "Same", proto: .http, address: "b.invalid", port: 443)
        let c = ProxyConfig(name: "Third", proto: .http, address: "c.invalid", port: 443)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store: ServerStore
        let manager: ConnectionManager
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let failStart = OSAllocatedUnfairLock(initialState: false)
        let wrongProfile = OSAllocatedUnfairLock(initialState: false)
        var requests: [String] = []
        var holdFirst = false
        var holdSecond = false
        var returnOld = false
        var throwFirst = false
        var completeCount = 0

        init() {
            store = ServerStore(fileURL: directory.appendingPathComponent("store.json"))
            store.settings.mode = .tun
            store.settings.notifyOnConnect = false
            store.addManualServers([a, b, c])
            store.select(a.id)
            let starts = starts, stops = stops, failStart = failStart, wrongProfile = wrongProfile
            manager = ConnectionManager(nativeCore: .init(
                start: { _, _ in
                    starts.withLock { $0 += 1 }
                    if failStart.withLock({ $0 }) { throw CocoaError(.fileReadUnknown) }
                },
                stop: { stops.withLock { $0 += 1 } }, snapshot: { _ in nil },
                confirmStart: { _, _ in !wrongProfile.withLock { $0 } }
            ), monitorNetwork: false)
            manager.autoReconnect = false
            manager.networkSnapshot = { .init(device: "en0", gateways: [], dns: .init(services: [], resolvers: [])) }
            manager.bind(store)
            manager.moveSelector = { [weak self] _, tag in
                guard let self else { throw CancellationError() }
                self.requests.append(tag)
                defer { self.completeCount += 1 }
                let index = self.requests.count
                let end = ContinuousClock.now.advanced(by: .seconds(3))
                while (index == 1 ? self.holdFirst : self.holdSecond) && ContinuousClock.now < end {
                    // Model an exchange that can return even after cancellation.
                    if Task.isCancelled { await Task.yield() }
                    else { try await Task.sleep(for: .milliseconds(2)) }
                }
                if index == 1, self.throwFirst { throw ControlAPIClient.Failure.unreachable }
                return self.returnOld ? ProfileTags.server(self.a.id) : tag
            }
        }

        func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(2))
            while !condition() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(condition(), file: file, line: line)
        }

        func start() async throws {
            manager.connect(to: a)
            try await wait { manager.tunActive }
            XCTAssertEqual(manager.activeServerID, a.id)
        }

        func readBack() -> UUID? {
            store.flushPendingSave()
            return ServerStore(fileURL: directory.appendingPathComponent("store.json")).selectedServerID
        }

        func cleanUp() {
            holdFirst = false
            holdSecond = false
            manager.disconnect()
            store.flushPendingSave()
            try? FileManager.default.removeItem(at: directory)
        }

        func post(_ id: UUID) throws -> ControlResponse {
            let backend = AppControlBackend(store: store, connection: manager)
            return ControlRouter(backend: backend).handle(.init(
                method: "POST", path: "/v1/connect",
                body: try JSONSerialization.data(withJSONObject: ["serverID": id.uuidString])))
        }
    }

    func testControlRequestIsPendingUntilTheCoreConfirms() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let response = try f.post(f.b.id)
        XCTAssertEqual(response.status, 202)
        let state = AppControlBackend(store: f.store, connection: f.manager).state()
        XCTAssertNil(state.activeServerID)
        XCTAssertEqual(state.activeServerName, "")
        XCTAssertEqual(state.pendingServerID, f.b.id)
        XCTAssertEqual(f.manager.pendingServerName, f.b.name)
        XCTAssertEqual(f.readBack(), f.a.id)
        try await f.wait { f.manager.tunActive }
        XCTAssertEqual(f.readBack(), f.b.id)
        XCTAssertNil(f.manager.pendingServerID)
        XCTAssertEqual(f.manager.activeServerID, f.b.id)
        f.manager.disconnect()
        XCTAssertNil(f.manager.activeServerID)
        XCTAssertEqual(f.manager.activeServerName, "")
        XCTAssertEqual(f.readBack(), f.b.id)
    }

    func testInvalidRouteRejectsSwitchWithoutOverwritingSelectionOrStoppingCore() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.store.settings.customRules = [.init(target: .server(UUID()), domains: ["private.invalid"])]
        XCTAssertEqual(try f.post(f.b.id).status, 409)
        XCTAssertEqual(try f.post(UUID()).status, 404)
        XCTAssertEqual(f.manager.activeServerID, f.a.id)
        XCTAssertNil(f.manager.pendingServerID)
        XCTAssertNotNil(f.manager.configurationIssue)
        XCTAssertEqual(f.readBack(), f.a.id)
        XCTAssertTrue(f.requests.isEmpty)
        XCTAssertEqual(f.stops.withLock { $0 }, 0)
    }

    func testSelectorKeepsConfirmedServerUntilReadBackAndCoalescesRapidClicks() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.holdFirst = true
        XCTAssertEqual(try f.post(f.b.id).status, 202)
        try await f.wait { f.requests.count == 1 }
        XCTAssertEqual(f.manager.activeServerID, f.a.id)
        XCTAssertEqual(f.readBack(), f.a.id)
        f.manager.connectAndRemember(to: f.a)
        f.manager.connectAndRemember(to: f.c)
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(f.requests, [ProfileTags.server(f.b.id)])
        XCTAssertEqual(f.manager.protectedServerIDs, [f.a.id, f.b.id, f.c.id])
        XCTAssertEqual(f.manager.pendingServerID, f.c.id)
        XCTAssertEqual(f.readBack(), f.a.id)
        f.holdFirst = false
        try await f.wait { f.manager.pendingServerID == nil }
        XCTAssertEqual(f.requests, [f.b, f.c].map { ProfileTags.server($0.id) })
        XCTAssertEqual(f.readBack(), f.c.id)
        XCTAssertEqual(f.manager.activeServerID, f.c.id)
        XCTAssertEqual(f.manager.activeServerName, f.c.name)
        XCTAssertEqual(f.starts.withLock { $0 }, 1)
    }

    func testSupersededButConfirmedProfileIsProtectedUntilNextReadback() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.holdFirst = true
        f.holdSecond = true
        f.manager.connectAndRemember(to: f.b)
        try await f.wait { !f.requests.isEmpty }
        f.manager.connectAndRemember(to: f.c)
        f.holdFirst = false
        try await f.wait { f.requests.count == 2 }
        XCTAssertEqual(f.manager.activeServerID, f.b.id)
        XCTAssertEqual(f.manager.pendingServerID, f.c.id)
        XCTAssertEqual(f.manager.protectedServerIDs, [f.b.id, f.c.id])
        XCTAssertEqual(f.readBack(), f.a.id)
        f.holdSecond = false
        try await f.wait { f.manager.pendingServerID == nil }
        XCTAssertEqual(f.readBack(), f.c.id)
    }

    func testQueuedServerReplacedDuringFirstWriteIsNeverSent() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.holdFirst = true
        f.manager.connectAndRemember(to: f.b)
        try await f.wait { !f.requests.isEmpty }
        f.manager.connectAndRemember(to: f.c)
        var changed = f.c
        changed.address = "changed.invalid"
        f.store.replaceServer(changed)
        f.holdFirst = false
        try await f.wait { f.manager.pendingServerID == nil }
        XCTAssertEqual(f.manager.activeServerID, f.b.id)
        XCTAssertEqual(f.readBack(), f.a.id)
        XCTAssertEqual(f.requests, [ProfileTags.server(f.b.id)])
        XCTAssertNotNil(f.manager.configurationIssue)
        XCTAssertEqual(f.starts.withLock { $0 }, 1)
    }

    #if DEBUG
    func testMixedCommunityListMatchesEitherDomainOrSubnetAndAllowsHotSwitch() async throws {
        let id = "telegram"
        let list = CommunityListManager.Cached(domains: ["example.invalid"], ips: ["192.0.2.0/24"])
        try await CommunityListManager.CacheOverride.$fixtures.withValue([id: list]) {
            let f = Fixture()
            defer { f.cleanUp() }
            f.store.settings.communityLists = [id]
            f.store.settings.communityListTarget = .block
            f.store.settings.routingPreset = .global
            let settings = f.store.settings
            let first = try XCTUnwrap(CommunityListManager.rules(for: settings).first)
            XCTAssertEqual(CommunityListManager.rules(for: settings), [first])
            let config = VeilCoreProfileBuilder.buildRunConfig(active: f.a, allServers: f.store.allServers,
                settings: settings, ports: InboundPorts(), includeTun: true, controlPort: 0, controlSecret: "")
            let options = try XCTUnwrap(config["options"] as? [String: Any])
            let entries = try XCTUnwrap(options["routingRules"] as? [[String: Any]])
            XCTAssertTrue(entries.contains { $0["domain"] as? [String] == ["domain:example.invalid"] && $0["ip"] == nil })
            XCTAssertTrue(entries.contains { $0["ip"] as? [String] == list.ips && $0["domain"] == nil })
            try await f.start()
            f.manager.connectAndRemember(to: f.b)
            try await f.wait { f.manager.pendingServerID == nil }
            XCTAssertEqual(f.requests, [ProfileTags.server(f.b.id)])
            XCTAssertEqual(f.starts.withLock { $0 }, 1)
        }
    }
    #endif

    func testSwitchBackToOriginalIsNotDropped() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.holdFirst = true
        f.manager.connectAndRemember(to: f.b)
        try await f.wait { !f.requests.isEmpty }
        f.manager.connectAndRemember(to: f.a)
        f.holdFirst = false
        try await f.wait { f.manager.pendingServerID == nil }
        XCTAssertEqual(f.requests, [f.b, f.a].map { ProfileTags.server($0.id) })
        XCTAssertEqual(f.manager.activeServerID, f.a.id)
        XCTAssertEqual(f.readBack(), f.a.id)
    }

    func testReadBackOfOriginalProfileKeepsItRunningWithoutRestart() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.returnOld = true
        f.manager.connectAndRemember(to: f.b)
        try await f.wait { f.manager.pendingServerID == nil }
        XCTAssertEqual(f.manager.activeServerID, f.a.id)
        XCTAssertEqual(f.readBack(), f.a.id)
        XCTAssertTrue(f.manager.tunActive)
        XCTAssertNotNil(f.manager.configurationIssue)
        XCTAssertEqual(f.starts.withLock { $0 }, 1)
    }

    func testUncertainFirstPutRestartsWithLatestTargetAndFreshControlToken() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        let oldSecret = try XCTUnwrap(f.manager.controlClient).secret
        f.holdFirst = true
        f.throwFirst = true
        f.manager.connectAndRemember(to: f.b)
        try await f.wait { !f.requests.isEmpty }
        f.manager.connectAndRemember(to: f.c)
        f.holdFirst = false
        try await f.wait { f.manager.activeServerID == f.c.id }
        XCTAssertEqual(f.requests.count, 1)
        XCTAssertEqual(f.starts.withLock { $0 }, 2)
        XCTAssertEqual(f.readBack(), f.c.id)
        XCTAssertTrue(f.manager.controlClient?.secret != oldSecret)
    }

    func testStopDiscardsLateReplyAndQueuedRequest() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.holdFirst = true
        f.manager.connectAndRemember(to: f.b)
        try await f.wait { !f.requests.isEmpty }
        f.manager.connectAndRemember(to: f.c)
        f.manager.disconnect()
        f.holdFirst = false
        try await f.wait { f.completeCount == 1 }
        XCTAssertEqual(f.manager.state, .disconnected)
        XCTAssertNil(f.manager.pendingServerID)
        XCTAssertNil(f.manager.activeServerID)
        XCTAssertEqual(f.requests.count, 1)
        XCTAssertEqual(f.readBack(), f.a.id)
    }

    func testRecoveryDuringSelectorUsesLatestTargetAndIgnoresLateReply() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.holdFirst = true
        f.manager.connectAndRemember(to: f.b)
        try await f.wait { !f.requests.isEmpty }
        f.manager.connectAndRemember(to: f.c)
        f.manager.reconnect(forceTransportRefresh: true)
        try await f.wait { f.manager.activeServerID == f.c.id }
        f.holdFirst = false
        try await f.wait { f.completeCount == 1 }
        XCTAssertEqual(f.manager.activeServerID, f.c.id)
        XCTAssertEqual(f.readBack(), f.c.id)
        XCTAssertEqual(f.starts.withLock { $0 }, 2)
    }

    func testHelperFailureLeavesNoPhantomActiveServerAndPreservesPreference() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.failStart.withLock { $0 = true }
        f.store.settings.tunnelMTU = 1330
        f.manager.connectAndRemember(to: f.b)
        XCTAssertEqual(f.manager.state, .connecting)
        XCTAssertNil(f.manager.activeServerID)
        XCTAssertEqual(f.manager.pendingServerID, f.b.id)
        try await f.wait { f.manager.pendingServerID == nil }
        XCTAssertNil(f.manager.activeServerID)
        XCTAssertEqual(f.manager.activeServerName, "")
        XCTAssertNil(f.manager.activeServer)
        XCTAssertNil(f.manager.appliedRouting)
        XCTAssertEqual(f.manager.lastFailure?.stage, "tun")
        XCTAssertTrue(f.requests.isEmpty)
        XCTAssertEqual(f.readBack(), f.a.id)
    }

    func testHelperSuccessWithoutMatchingHealthIsNotAConfirmation() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        f.wrongProfile.withLock { $0 = true }
        f.manager.connectAndRemember(to: f.c)
        try await f.wait { f.manager.pendingServerID == nil }
        XCTAssertEqual(f.manager.lastFailure?.stage, "tun-health")
        XCTAssertNil(f.manager.activeServerID)
        XCTAssertEqual(f.readBack(), f.a.id)
    }

    func testReplacementUnderSameIDDuringStartCannotBeRemembered() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        f.manager.connectAndRemember(to: f.b)
        var replacement = f.b
        replacement.address = "different.invalid"
        f.store.replaceServer(replacement)
        try await f.wait { f.manager.tunActive }
        XCTAssertEqual(f.readBack(), f.a.id)
        XCTAssertEqual(f.manager.activeServer?.address, f.b.address)
        XCTAssertFalse(f.manager.connectAndRemember(to: f.b))
    }

    func testMissingLocalBinaryDoesNotStopWorkingTunnel() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.manager.locateCore = { nil }
        f.store.settings.mode = .systemProxy
        XCTAssertFalse(f.manager.connectAndRemember(to: f.b))
        XCTAssertEqual(f.manager.activeServerID, f.a.id)
        XCTAssertTrue(f.manager.tunActive)
        let state = AppControlBackend(store: f.store, connection: f.manager).state()
        XCTAssertEqual(state.mode, TunnelMode.tun.rawValue)
        XCTAssertTrue(state.processRoutingAvailable)
        XCTAssertEqual(f.stops.withLock { $0 }, 0)
        XCTAssertEqual(f.readBack(), f.a.id)
    }

    func testRecoveryDoesNotChangeSelectionAndRuntimeChangesRequireRestart() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.start()
        f.store.select(f.b.id)
        f.manager.reconnect()
        try await f.wait { f.manager.tunActive }
        XCTAssertEqual(f.readBack(), f.b.id)
        for edit in 0..<4 {
            switch edit {
            case 0: f.store.settings.logLevel = .debug
            case 1: f.store.settings.socksPort += 1
            case 2: f.store.settings.clashAPIEnabled.toggle()
            default: f.store.settings.balancerStrategy = .random
            }
            f.manager.connectAndRemember(to: edit % 2 == 0 ? f.c : f.b)
            XCTAssertEqual(f.manager.state, .connecting)
            try await f.wait { f.manager.tunActive }
        }
        XCTAssertEqual(f.starts.withLock { $0 }, 6)
        XCTAssertTrue(f.requests.isEmpty)
    }
}
#endif
