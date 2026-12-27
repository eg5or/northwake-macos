import XCTest
@testable import Veil

@MainActor
final class SubscriptionRedirectStoreTests: XCTestCase {
    private let issue = SubscriptionRedirectIssue.approvalRequired(
        origin: "https://a.invalid", destination: "https://b.invalid"
    )

    private func withStore(legacyJSON: String? = nil,
                           _ body: @MainActor (ServerStore, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("store.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = Keychain.swapVaultForTesting(Keychain.inMemoryVaultForTesting())
        defer { Keychain.swapVaultForTesting(previous) }
        if let legacyJSON { try Data(legacyJSON.utf8).write(to: file) }
        let store = ServerStore(fileURL: file)
        defer { store.flushPendingSave() }
        store.settings.sendHwid = false
        try await body(store, file)
    }

    private func add(_ name: String, to store: ServerStore) throws -> Subscription {
        let node = ProxyConfig(name: name, proto: .vless, address: "old.invalid", port: 443)
        let id = try XCTUnwrap(store.addOrUpdateSubscription(
            name: name, url: "https://a.invalid/sub/\(name)", servers: [node],
            metadata: .init(), format: .links
        ))
        return try XCTUnwrap(store.subscriptions.first { $0.id == id })
    }

    private func result(_ name: String) -> SubscriptionFetcher.Result {
        let node = ProxyConfig(name: name, proto: .vless, address: "new.invalid", port: 443)
        return .init(payload: .init(raw: "", format: .links, servers: [node], configJSON: nil),
                     metadata: .init())
    }

    private func requestApproval(_ source: Subscription, in store: ServerStore) async {
        let refreshed = await SubscriptionService.refresh(source, into: store) { url, hwid, _, origins in
            XCTAssertEqual(url, source.url)
            XCTAssertNil(hwid)
            XCTAssertEqual(origins, [])
            throw self.issue
        }
        XCTAssertFalse(refreshed)
        XCTAssertEqual(store.redirectIssues[source.id], issue)
    }

    func testChangedDeviceAndAgentPolicyDiscardsAStaleResponse() async throws {
        for change in 0..<4 {
            try await withStore { store, _ in
                let source = try add("policy", to: store)
                let refreshed = await SubscriptionService.refresh(source, into: store) { _, hwid, agent, _ in
                    XCTAssertNil(hwid)
                    XCTAssertNil(agent)
                    switch change {
                    case 0: store.settings.sendHwid = true
                    case 1: store.settings.userAgentOverride = "Example"
                    case 2: store.mutateSubscription(id: source.id) { $0.sendHWID = true }
                    default: store.mutateSubscription(id: source.id) { $0.requestAs = .singbox }
                    }
                    return self.result("stale")
                }
                XCTAssertFalse(refreshed)
                XCTAssertEqual(store.subscriptions.first?.servers.first?.name, "policy")
            }
        }
    }

    func testLegacyHTTPNeverBuildsADeviceOrAgentHeader() async throws {
        try await withStore { store, _ in
            let source = try add("http", to: store)
            store.settings.sendHwid = true
            store.settings.userAgentOverride = "Example"
            store.mutateSubscription(id: source.id) { $0.url = "http://legacy.invalid/test" }
            let updated = try XCTUnwrap(store.subscriptions.first)
            let refreshed = await SubscriptionService.refresh(updated, into: store) { _, hwid, agent, _ in
                XCTAssertNil(hwid)
                XCTAssertNil(agent)
                return self.result("fresh")
            }
            XCTAssertTrue(refreshed)
        }
    }

    func testDeniedRefreshPreservesLastGoodNodesTimestampAndSelection() async throws {
        try await withStore { store, file in
            let source = try add("first", to: store)
            let selected = try XCTUnwrap(source.servers.first?.id)
            XCTAssertNotNil(source.lastUpdated)
            store.select(selected)
            await requestApproval(source, in: store)

            XCTAssertEqual(store.subscriptions.first?.servers, source.servers)
            XCTAssertEqual(store.subscriptions.first?.lastUpdated, source.lastUpdated)
            XCTAssertEqual(store.selectedServerID, selected)
            store.flushPendingSave()
            let reopened = ServerStore(fileURL: file)
            XCTAssertEqual(reopened.selectedServerID, selected)
            XCTAssertEqual(reopened.subscriptions.first?.servers, source.servers)
            XCTAssertTrue(reopened.redirectIssues.isEmpty)
            XCTAssertFalse(reopened.approveRedirect(issue, for: source.id))
        }
    }

    func testApprovalPersistsOnlyForTheApprovedSubscriptionAndCanBeRevoked() async throws {
        try await withStore { store, file in
            let first = try add("first", to: store)
            let second = try add("second", to: store) // Same origin, different subscription.
            await requestApproval(first, in: store)
            XCTAssertFalse(store.approveRedirect(issue, for: second.id))
            XCTAssertTrue(store.approveRedirect(issue, for: first.id))
            store.flushPendingSave()

            let reopened = ServerStore(fileURL: file)
            defer { reopened.flushPendingSave() }
            let approved = try XCTUnwrap(reopened.subscriptions.first { $0.id == first.id })
            XCTAssertEqual(approved.trustedRedirectOrigins, ["https://b.invalid"])
            for source in [first, second] {
                // A view may still hold the pre-approval value. Use the store's current grants.
                let refreshed = await SubscriptionService.refresh(source, into: reopened) { url, hwid, _, origins in
                    XCTAssertEqual(url, source.url)
                    XCTAssertNil(hwid)
                    XCTAssertEqual(origins, source.id == first.id ? ["https://b.invalid"] : [])
                    return self.result("updated")
                }
                XCTAssertTrue(refreshed)
                XCTAssertEqual(reopened.subscriptions.first { $0.id == source.id }?.servers.first?.name, "updated")
                XCTAssertNil(reopened.redirectIssues[source.id])
            }

            reopened.revokeRedirects(for: first.id)
            reopened.flushPendingSave()
            let revoked = ServerStore(fileURL: file)
            defer { revoked.flushPendingSave() }
            let current = try XCTUnwrap(revoked.subscriptions.first { $0.id == first.id })
            XCTAssertEqual(current.trustedRedirectOrigins ?? [], [])
            await requestApproval(current, in: revoked)
        }
    }

    func testChangingThePathOrReplacingTheSourceInvalidatesPendingApproval() async throws {
        try await withStore { store, _ in
            let first = try add("first", to: store)
            await requestApproval(first, in: store)
            store.mutateSubscription(id: first.id) { $0.url = "https://a.invalid/sub/changed" }
            XCTAssertNil(store.redirectIssues[first.id])
            XCTAssertFalse(store.approveRedirect(issue, for: first.id))

            let changed = try XCTUnwrap(store.subscriptions.first)
            await requestApproval(changed, in: store)
            store.removeSubscription(id: changed.id)
            let replacement = try add("changed", to: store)
            XCTAssertNotEqual(replacement.id, changed.id)
            XCTAssertNil(store.redirectIssues[changed.id])
            XCTAssertFalse(store.approveRedirect(issue, for: changed.id))
            XCTAssertFalse(store.approveRedirect(issue, for: replacement.id))
            XCTAssertEqual(replacement.trustedRedirectOrigins ?? [], [])
        }
    }

    func testBlockedAndExcessiveRedirectsCannotBeApproved() async throws {
        try await withStore { store, _ in
            let source = try add("first", to: store)
            for failure in [SubscriptionRedirectIssue.blocked, .tooMany] {
                let refreshed = await SubscriptionService.refresh(source, into: store) { _, _, _, _ in
                    throw failure
                }
                XCTAssertFalse(refreshed)
                XCTAssertFalse(store.approveRedirect(failure, for: source.id))
                XCTAssertFalse(store.approveRedirect(issue, for: source.id))
                XCTAssertEqual(store.subscriptions.first?.trustedRedirectOrigins ?? [], [])
                XCTAssertEqual(store.subscriptions.first?.servers, source.servers)
            }
        }
    }

    func testOlderFailureCannotOverwriteNewerSuccessOrConversely() async throws {
        try await withStore { store, _ in
            let source = try add("first", to: store)
            // Complete the second request inside the first for deterministic completion order.
            let lateFailure = await SubscriptionService.refresh(source, into: store) { _, _, _, _ in
                let latest = await SubscriptionService.refresh(source, into: store) { _, _, _, _ in
                    self.result("latest")
                }
                XCTAssertTrue(latest)
                throw self.issue
            }
            XCTAssertFalse(lateFailure)
            XCTAssertNil(store.redirectIssues[source.id])
            let current = try XCTUnwrap(store.subscriptions.first)
            XCTAssertEqual(current.servers.first?.name, "latest")

            let lateSuccess = await SubscriptionService.refresh(current, into: store) { _, _, _, _ in
                await self.requestApproval(current, in: store)
                return self.result("obsolete")
            }
            XCTAssertFalse(lateSuccess)
            XCTAssertEqual(store.redirectIssues[source.id], issue)
            XCTAssertEqual(store.subscriptions.first?.servers, current.servers)
            XCTAssertEqual(store.subscriptions.first?.lastUpdated, current.lastUpdated)
        }
    }

    func testLegacyStoreStartsWithoutTrustedDestinations() async throws {
        let json = """
        {"subscriptions":[{"id":"00000000-0000-4000-8000-000000000001","name":"Legacy",
          "url":"https://a.invalid/sub/legacy","servers":[],"autoUpdate":true,"isCollapsed":false}]}
        """
        try await withStore(legacyJSON: json) { store, _ in
            let source = try XCTUnwrap(store.subscriptions.first)
            XCTAssertEqual(source.name, "Legacy")
            XCTAssertEqual(source.trustedRedirectOrigins ?? [], [])
            await requestApproval(source, in: store)
        }
    }
}

// The readiness policy uses the same in-memory profile, fake engine and
// injected transport as the redirect tests. No system proxy or real TUN.
extension SubscriptionRedirectStoreTests {
    private func makeConnectedFixture() async throws -> ConnectionManager {
        let subject = ConnectionManager(nativeCore: .init(
            start: { _, _ in }, stop: {}, snapshot: { _ in nil }
        ), monitorNetwork: false)
        subject.mode = .tun
        subject.networkSnapshot = { .init(device: "en0", gateways: [], dns: .init(services: [], resolvers: [])) }
        subject.refreshNetwork = { _ in true }
        subject.wakeDefaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        subject.wakeProbe = WakeProbe(request: { _ in .inconclusive })
        var server = ProxyConfig(name: "Fixture", proto: .trojan, address: "127.0.0.1", port: 443)
        server.password = "sample"
        subject.connect(to: server)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while subject.state == .connecting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(subject.tunActive)
        return subject
    }

    func testRevocationCancelsAnInFlightUpdateAndChangingURLDropsSavedApprovals() async throws {
        try await withStore { store, _ in
            let source = try add("revoke", to: store)
            await requestApproval(source, in: store)
            XCTAssertTrue(store.approveRedirect(issue, for: source.id))
            let applied = await SubscriptionService.refresh(source, into: store) { _, _, _, allowed in
                XCTAssertEqual(allowed, ["https://b.invalid"])
                store.revokeRedirects(for: source.id)
                return self.result("late")
            }
            XCTAssertFalse(applied)
            XCTAssertEqual(store.subscriptions.first?.servers, source.servers)
            await requestApproval(source, in: store)
            XCTAssertTrue(store.approveRedirect(issue, for: source.id))
            store.mutateSubscription(id: source.id) { $0.url = "https://a.invalid/new-account" }
            XCTAssertNil(store.subscriptions.first?.trustedRedirectOrigins)
        }
    }

    func testWaitingForTUNIsOptInAndSurvivesPersistence() async throws {
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).autoUpdateOnlyWhileTUN)
        try await withStore { store, file in
            let disconnected = ConnectionManager(monitorNetwork: false)
            XCTAssertTrue(SubscriptionService.canAutoUpdate(store, connection: disconnected))
            store.settings.autoUpdateOnlyWhileTUN = true
            store.save()
            store.flushPendingSave()
            let reopened = ServerStore(fileURL: file)
            XCTAssertTrue(reopened.settings.autoUpdateOnlyWhileTUN)
            XCTAssertFalse(SubscriptionService.canAutoUpdate(reopened, connection: disconnected))
        }
    }

    func testLateNetworkAndWakeWaitForHealthyTUNAndFetchOnlyOnce() async throws {
        try await withStore { store, _ in
            let source = try add("wait", to: store)
            store.mutateSubscription(id: source.id) { $0.lastUpdated = nil }
            store.settings.mode = .tun
            store.settings.autoUpdateOnlyWhileTUN = true
            let subject = try await makeConnectedFixture()
            defer { subject.disconnect() }
            var count = 0
            let load: SubscriptionService.Loader = { _, _, _, _ in
                count += 1
                return self.result("fresh")
            }
            func check() async {
                await SubscriptionService.refreshDue(store, connection: subject, fetch: load)
            }
            await check() // no initial path
            subject.observedInitialPath = true
            subject.isNetworkSatisfied = false
            await check()
            subject.isNetworkSatisfied = true
            subject.isSleeping = true
            await check()
            subject.isSleeping = false
            subject.networkRecoveryTask = Task {}
            await check()
            subject.networkRecoveryTask = nil
            subject.lastNetwork = nil
            await check()
            subject.lastNetwork = .init(device: nil, gateways: [], dns: .init(services: [], resolvers: []))
            await check()
            subject.lastNetwork = subject.networkSnapshot()
            for state in [WakeCheckStatus.checking, .reconnecting, .failed, .inconclusive] {
                subject.wakeCheckStatus = state
                await check()
            }
            subject.wakeCheckStatus = .online
            subject.degradedReason = "offline"
            await check()
            subject.degradedReason = nil
            subject.mode = .systemProxy
            await check()
            subject.mode = .tun
            XCTAssertEqual(count, 0)
            await check()
            await check()
            XCTAssertEqual(count, 1)
            XCTAssertEqual(store.subscriptions.first?.servers.first?.name, "fresh")
        }
    }

    func testDisconnectDuringBackgroundRefreshPreservesSourcesAndManualUpdates() async throws {
        try await withStore { store, _ in
            let first = try add("before", to: store)
            let second = try add("another", to: store)
            for id in [first.id, second.id] {
                store.mutateSubscription(id: id) { $0.lastUpdated = nil }
            }
            store.settings.mode = .tun
            store.settings.autoUpdateOnlyWhileTUN = true
            let subject = try await makeConnectedFixture()
            subject.observedInitialPath = true
            var count = 0
            await SubscriptionService.refreshDue(store, connection: subject) { _, _, _, _ in
                count += 1
                subject.disconnect()
                return self.result("late")
            }
            XCTAssertEqual(count, 1)
            XCTAssertEqual(store.subscriptions.map(\.servers), [first.servers, second.servers])
            XCTAssertTrue(store.subscriptions.allSatisfy { $0.lastUpdated == nil })
            let manual = await SubscriptionService.refresh(first, into: store) { _, _, _, _ in
                self.result("manual")
            }
            XCTAssertTrue(manual)
            XCTAssertEqual(store.subscriptions.first?.servers.first?.name, "manual")
        }
    }

    func testAutomaticRefreshDoesNotCompeteWithManualWorkOrPendingConsent() async throws {
        try await withStore { store, _ in
            let source = try add("source", to: store)
            store.mutateSubscription(id: source.id) { $0.lastUpdated = nil }
            let subject = ConnectionManager(monitorNetwork: false)
            let never: SubscriptionService.Loader = { _, _, _, _ in
                XCTFail("Unwanted automatic refresh")
                throw CancellationError()
            }
            await SubscriptionService.refresh(source, into: store) { _, _, _, _ in
                await SubscriptionService.refreshDue(store, connection: subject, fetch: never)
                throw self.issue
            }
            await SubscriptionService.refreshDue(store, connection: subject, fetch: never)
            XCTAssertEqual(store.redirectIssues[source.id], issue)
            XCTAssertTrue(store.approveRedirect(issue, for: source.id))
            let clock = ContinuousClock.now
            XCTAssertTrue(store.reserveAutomaticRefresh(id: source.id, now: clock))
            XCTAssertFalse(store.reserveAutomaticRefresh(id: source.id, now: clock.advanced(by: .seconds(59))))
            XCTAssertTrue(store.reserveAutomaticRefresh(id: source.id, now: clock.advanced(by: .seconds(60))))
        }
    }
}
