import Foundation
import os

/// Refreshes subscription profiles from their URLs.
@MainActor
enum SubscriptionService {

    private static let log = Logger(subsystem: "io.github.eg5or.northwake.mac", category: "sub-refresh")

    typealias Loader = @MainActor (String, String?, String?, [String]) async throws -> SubscriptionFetcher.Result

    /// Refresh a single subscription by URL and write results into the store.
    @discardableResult
    static func refresh(_ source: Subscription, into store: ServerStore,
                        fetch: Loader? = nil) async -> Bool {
        await refresh(source, into: store, permitted: { true }, fetch: fetch)
    }

    private static func refresh(_ source: Subscription, into store: ServerStore,
                                permitted: @escaping SubscriptionFetcher.CurrentCheck,
                                fetch: Loader?) async -> Bool {
        guard !Task.isCancelled, permitted(), let url = source.url,
              let sub = store.subscriptions.first(where: { $0.id == source.id }),
              let token = store.beginRefresh(id: sub.id, url: url) else { return false }
        defer { store.finishRefresh(token, id: sub.id) }

        // A per-subscription toggle wins over the global one; a panel that
        // answered `x-hwid-not-supported` is never asked again.
        let secure = URL(string: url)?.scheme?.lowercased() == "https"
        let sendHWID = secure && sub.sendsDeviceID(global: store.settings.sendHwid)
        let hwid = sendHWID ? DeviceID.hwid(for: sub.id) : nil
        let userAgent = secure ? sub.requestUserAgent(global: store.settings.userAgentOverride) : nil
        // Re-evaluate the effective header policy before every retry and
        // redirect, including same-origin requests. A sent request is final.
        let current: SubscriptionFetcher.CurrentCheck = { [weak store] in
            guard let store, permitted(), store.isCurrentRefresh(token, id: sub.id, url: url),
                  let live = store.subscriptions.first(where: { $0.id == sub.id }) else { return false }
            return !secure || (live.sendsDeviceID(global: store.settings.sendHwid) == sendHWID
                && live.requestUserAgent(global: store.settings.userAgentOverride) == userAgent)
        }

        do {
            let trusted = sub.trustedRedirectOrigins ?? []
            let result: SubscriptionFetcher.Result
            if let fetch {
                result = try await fetch(url, hwid, userAgent, trusted)
            } else {
                result = try await SubscriptionFetcher.fetch(
                    url, hwid: hwid, userAgent: userAgent, trustedRedirectOrigins: trusted, isCurrent: current
                )
            }
            guard !Task.isCancelled, current() else { return false }
            if result.metadata.hwidStatus == .notSupported {
                store.mutateSubscription(id: sub.id) { $0.sendHWID = false }
            }
            guard !result.servers.isEmpty else {
                // Keep the last known good node list rather than emptying the
                // group because one refresh came back unusable.
                store.mutateSubscription(id: sub.id) { $0.apply(result.metadata) }
                return false
            }
            let name = result.metadata.profileTitle ?? sub.name
            return store.addOrUpdateSubscription(name: name, url: url,
                                                 servers: result.servers,
                                                 groups: result.payload.groups,
                                                 metadata: result.metadata,
                                                 format: result.payload.format,
                                                 skipped: result.payload.skipped,
                                                 updating: sub.id) != nil
        } catch let issue as SubscriptionRedirectIssue {
            guard !Task.isCancelled, current() else { return false }
            store.recordRedirectIssue(issue, token: token, id: sub.id, url: url)
            return false
        } catch is CancellationError {
            return false
        } catch SubscriptionFetcher.FetchError.maxDevicesReached {
            guard !Task.isCancelled, current() else { return false }
            store.mutateSubscription(id: sub.id) { $0.hwidStatus = .maxDevicesReached }
            return false
        } catch {
            // A failed refresh used to look exactly like "nothing changed".
            // The reason goes to the log; the URL never does.
            log.error("subscription refresh failed (code \((error as NSError).code, privacy: .public))")
            return false
        }
    }

    /// This gates when we start requests. Split routing still decides the
    /// actual path, and a request already sent cannot be recalled.
    static func canAutoUpdate(_ store: ServerStore, connection: ConnectionManager) -> Bool {
        guard store.settings.autoUpdateSubscriptions else { return false }
        guard store.settings.autoUpdateOnlyWhileTUN else { return true }
        return store.settings.mode == .tun && connection.observedInitialPath && connection.canCheckTunnel
            && connection.networkRecoveryTask == nil && connection.lastNetwork?.device != nil
            && connection.degradedReason == nil
            && (connection.wakeCheckStatus == .idle || connection.wakeCheckStatus == .online)
    }

    /// Read each source again after every suspension. Its settings, last
    /// successful refresh or redirect approval may have changed in the meantime.
    static func refreshDue(_ store: ServerStore, connection: ConnectionManager,
                           fetch: Loader? = nil) async {
        guard canAutoUpdate(store, connection: connection) else { return }
        for id in store.subscriptions.map(\.id) {
            guard !Task.isCancelled, canAutoUpdate(store, connection: connection) else { return }
            guard let sub = store.subscriptions.first(where: { $0.id == id }),
                  sub.autoUpdate, !sub.isManual, sub.url != nil else { continue }
            let interval = sub.refreshInterval(defaultHours: store.settings.autoUpdateIntervalHours)
            guard sub.lastUpdated.map({ Date().timeIntervalSince($0) >= interval }) ?? true,
                  store.reserveAutomaticRefresh(id: id) else { continue }
            _ = await refresh(sub, into: store, permitted: {
                canAutoUpdate(store, connection: connection)
                    && store.subscriptions.first(where: { $0.id == id })?.autoUpdate == true
            }, fetch: fetch)
        }
    }

    /// Refresh every subscription regardless of staleness (manual "refresh all").
    /// The fetches run side by side, so one slow or dead panel holds the
    /// spinner for its own timeout rather than for everyone's in turn.
    static func refreshAll(_ store: ServerStore) async {
        let tasks = store.subscriptions.filter { !$0.isManual }.map { sub in
            Task { await refresh(sub, into: store) }
        }
        for task in tasks { _ = await task.value }
    }
}
