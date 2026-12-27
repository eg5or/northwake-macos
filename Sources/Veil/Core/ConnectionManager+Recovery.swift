#if os(macOS)
import AppKit
import Foundation
import Network
import SystemConfiguration

/// Public connectivity probes are independent of the core's local health
/// endpoint. No user-provided URL, token or shared URL storage is involved.
enum WakeCheckStatus: Equatable, Sendable {
    case idle, checking, online, inconclusive, reconnecting, failed
}

struct WakeProbe: Sendable {
    enum Result: Sendable, Equatable { case online, inconclusive, unreachable }

    enum Endpoint: String, CaseIterable, Sendable {
        case apple = "https://www.apple.com/library/test/success.html"
        case cloudflare = "https://cp.cloudflare.com/generate_204"

        func classify(status: Int, body: Data) -> Result {
            switch self {
            case .cloudflare:
                return status == 204 && body.isEmpty ? .online : .inconclusive
            case .apple:
                let html = String(decoding: body, as: UTF8.self).lowercased()
                return status == 200 && html.contains("<body>success</body>") ? .online : .inconclusive
            }
        }
    }

    var request: @Sendable (Endpoint) async -> Result = WakeProbe.fetch
    var retryDelay: Duration = .seconds(2)

    /// A valid response from either service is enough. Never force a
    /// reconnect for HTTP errors, login redirects or certificate failures.
    func verify() async throws -> Result {
        for round in 1...2 {
            try Task.checkCancellation()
            async let apple = request(.apple)
            async let cloudflare = request(.cloudflare)
            let pair = await [apple, cloudflare]
            try Task.checkCancellation()
            if pair.contains(.online) { return .online }
            if pair.contains(.inconclusive) { return .inconclusive }
            if round == 1 { try await Task.sleep(for: retryDelay) }
        }
        return .unreachable
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 4
        return config
    }

    private static func fetch(_ endpoint: Endpoint) async -> Result {
        let session = URLSession(configuration: configuration())
        defer { session.invalidateAndCancel() }
        do {
            try Task.checkCancellation()
            var request = URLRequest(url: URL(string: endpoint.rawValue)!)
            request.setValue("ConnectivityCheck", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect())
            guard let http = response as? HTTPURLResponse else { return .inconclusive }
            var body = Data()
            for try await byte in bytes {
                guard body.count < 1024 else { return .inconclusive }
                body.append(byte)
            }
            return endpoint.classify(status: http.statusCode, body: body)
        } catch let error as URLError {
            switch error.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .networkConnectionLost, .notConnectedToInternet:
                return .unreachable
            default:
                return .inconclusive
            }
        } catch {
            return .inconclusive
        }
    }
}

extension ConnectionManager {
    // MARK: - Northwake post-wake verification

    static let verifyAfterWakeKey = "northwake.verifyAfterWake"

    func cancelWakeCheck() {
        wakeCheckTask?.cancel()
        wakeCheckTask = nil
        checkOnRestore = false
        wakeCheckStatus = .idle
        wakeCheckedAt = nil
    }

    func checkTunnelNow() {
        beginWakeCheck(after: .zero)
    }

    /// Wait for local recovery before sending any opt-in external request.
    /// A second event during this check cannot schedule a parallel retry.
    private func beginWakeCheck(after delay: Duration = .seconds(4)) {
        guard wakeDefaults.bool(forKey: Self.verifyAfterWakeKey), canCheckTunnel else { return }
        let attempt = connectionAttempt
        let probe = wakeProbe
        wakeCheckStatus = .checking
        wakeCheckedAt = nil
        wakeCheckTask = Task { [weak self] in
            let token = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.wakeDefaults.bool(forKey: Self.verifyAfterWakeKey) else { return }
                    self.cancelWakeCheck()
                }
            }
            defer { NotificationCenter.default.removeObserver(token) }
            do {
                guard let self else { return }
                try await self.recoveryWait(delay)
                try Task.checkCancellation()
                // If Wi-Fi changes mid-probe, neither success nor failure
                // describes the new route. Recheck that route at most once.
                var result = WakeProbe.Result.inconclusive
                for pass in 0...1 {
                    if let pending = self.networkRecoveryTask { await pending.value }
                    try Task.checkCancellation()
                    guard self.connectionAttempt == attempt else { return }
                    guard self.wakeDefaults.bool(forKey: Self.verifyAfterWakeKey),
                          self.tunnelReadyForProbe else {
                        self.cancelWakeCheck()
                        return
                    }
                    guard let ready = self.lastNetwork, ready.device != nil else {
                        self.checkOnRestore = true
                        self.wakeCheckTask = nil
                        self.wakeCheckStatus = .inconclusive
                        return
                    }
                    if self.networkSnapshot() == ready {
                        let outcome = try await probe.verify()
                        try Task.checkCancellation()
                        if let pending = self.networkRecoveryTask { await pending.value }
                        try Task.checkCancellation()
                        guard self.connectionAttempt == attempt else { return }
                        if self.lastNetwork == ready, self.networkSnapshot() == ready {
                            result = outcome
                            break
                        }
                    }
                    if pass == 0 { self.scheduleNetworkRefresh() }
                }
                self.wakeCheckTask = nil
                self.wakeCheckStatus = .idle
                guard self.canCheckTunnel, self.wakeDefaults.bool(forKey: Self.verifyAfterWakeKey) else { return }
                self.wakeCheckedAt = Date()
                switch result {
                case .online:
                    self.wakeCheckStatus = .online
                case .inconclusive:
                    self.wakeCheckStatus = .inconclusive
                case .unreachable:
                    guard self.autoReconnect else { self.wakeCheckStatus = .failed; return }
                    self.wakeCheckStatus = .reconnecting
                    self.logEvent(.warn, component: .network,
                                  "two connectivity checks failed — restarting TUN", attempt: attempt)
                    self.reconnect(forceTransportRefresh: true)
                }
            } catch {
                // A sleep, path loss, preference change or new connection
                // already cancelled this task and owns the visible state.
            }
        }
    }

    // MARK: - Watchdog / auto-reconnect

    /// Restarts the tunnel for the active server without tearing down the
    /// transport or resetting the uptime clock. Used by the watchdog and by the
    /// localCore.onExit handler when the link dies unexpectedly.
    func reconnect(forceTransportRefresh: Bool = false) {
        guard !resumePendingSwitch(), let server = activeServer else { return }
        isReconnecting = true
        connect(to: server, forceTransportRefresh: forceTransportRefresh)
    }

    /// Read the active engine's failure window over loopback. A second
    /// failure confirms the problem before we restart the core.
    /// When `initialDelay` is set (e.g. after wake or network restore), the
    /// first check runs promptly instead of waiting for the idle interval.
    func startWatchdog(initialDelay: Duration? = nil) {
        stopWatchdog()
        guard isConnected, autoReconnect, isNetworkSatisfied, !isSleeping else { return }
        watchdogTask = Task { [weak self] in
            var failures = 0
            var pendingInitialDelay = initialDelay
            while !Task.isCancelled {
                let delay: Duration
                let tolerance: Duration
                if let initial = pendingInitialDelay {
                    pendingInitialDelay = nil
                    delay = initial
                    tolerance = .milliseconds(500)
                } else {
                    let interval = failures > 0 ? 10 : (ProcessInfo.processInfo.isLowPowerModeEnabled ? 300 : 180)
                    delay = .seconds(interval)
                    tolerance = .seconds(2)
                }
                do { try await Task.sleep(for: delay, tolerance: tolerance) }
                catch { return }
                guard let self, let client = self.controlClient, !self.isReconnecting else { return }
                if self.networkRecoveryTask != nil || (self.tunActive && self.lastNetwork == nil) {
                    failures = 0
                    continue
                }
                let attempt = self.connectionAttempt
                let health = await client.health()
                guard !Task.isCancelled, self.connectionAttempt == attempt, self.isConnected else { continue }
                if health?.ok == true || self.networkRecoveryTask != nil { failures = 0; continue }
                failures += 1
                if failures >= 2 {
                    self.logEvent(.warn, component: .connection,
                                  "core health check failed — reconnecting", attempt: attempt)
                    self.reconnect()
                    return
                }
            }
        }
    }

    func stopWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    // MARK: - Sleep / network recovery

    func setupNetworkMonitoring() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            // The default route may now run over a different interface, so the
            // cached network-service name is no longer trustworthy.
            SystemProxy.invalidateServiceCache()
            Task { @MainActor in
                self?.handleNetworkChange(satisfied: satisfied)
            }
        }
        let queue = DispatchQueue(label: "localCore.network")
        monitor.start(queue: queue)
        networkMonitor = monitor
        dnsMonitor = PhysicalInterface.observeDNSChanges { [weak self] in
            Task { @MainActor in self?.scheduleNetworkRefresh() }
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleWillSleep()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidWake()
            }
        }
    }

    func handleNetworkChange(satisfied: Bool) {
        let restored = satisfied && !isNetworkSatisfied
        let lost = observedInitialPath && !satisfied && isNetworkSatisfied
        observedInitialPath = true
        isNetworkSatisfied = satisfied
        guard satisfied else {
            if lost || wakeCheckTask != nil {
                cancelWakeCheck()
                checkOnRestore = tunActive && wakeDefaults.bool(forKey: Self.verifyAfterWakeKey)
            }
            lastNetwork = nil
            networkRecoveryTask?.cancel()
            networkRecoveryTask = nil
            stopWatchdog()
            return
        }
        if restored { startWatchdog(initialDelay: .seconds(3)) }
        scheduleNetworkRefresh(force: restored)
        if restored && checkOnRestore && !isSleeping {
            checkOnRestore = false
            beginWakeCheck()
        }
    }

    func handleWillSleep() {
        cancelWakeCheck()
        isSleeping = true
        lastNetwork = nil
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        stopWatchdog()
    }

    func handleDidWake() {
        isSleeping = false
        lastNetwork = nil
        startWatchdog(initialDelay: .seconds(3))
        scheduleNetworkRefresh(force: true, delay: .seconds(1))
        checkOnRestore = !isNetworkSatisfied && tunActive && wakeDefaults.bool(forKey: Self.verifyAfterWakeKey)
        if isNetworkSatisfied { beginWakeCheck() }
    }

    /// One worker owns a refresh through completion. Duplicate DNS, DHCP and
    /// path notifications cannot keep resetting the delay or cancel a POST.
    func scheduleNetworkRefresh(force: Bool = false, delay: Duration = .milliseconds(500)) {
        if force { lastNetwork = nil }
        guard isConnected, isNetworkSatisfied, !isSleeping, networkRecoveryTask == nil,
              let client = controlClient else { return }
        let attempt = connectionAttempt
        networkRecoveryTask = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.networkRecoveryTask = nil }
            }
            guard let self else { return }
            do {
                try await self.recoveryWait(delay)
                try await self.refreshCurrentPath(client: client, attempt: attempt)
            } catch {
                // A manual change, sleep or path loss now owns recovery.
            }
        }
    }

    private func refreshCurrentPath(client: ControlAPIClient, attempt: UUID) async throws {
        var readinessDelays = [1, 2, 4, 8].makeIterator()
        var failed: PhysicalInterface.Snapshot?
        while !Task.isCancelled, connectionAttempt == attempt, isConnected, isNetworkSatisfied, !isSleeping {
            let network = networkSnapshot()
            // NWPath may already report the tunnel as satisfied while the
            // underlying radio has not obtained a usable interface.
            if tunActive && network.device == nil {
                lastNetwork = nil
                guard let wait = readinessDelays.next() else {
                    logEvent(.warn, component: .network, "waiting for a physical network", attempt: attempt)
                    return // A later path, address or DNS notification will retry.
                }
                try await recoveryWait(.seconds(wait))
                continue
            }
            guard lastNetwork != network else { return }
            lastNetwork = nil
            let refreshed = await refreshNetwork(client)
            guard !Task.isCancelled, connectionAttempt == attempt, isConnected else { return }
            if networkSnapshot() != network {
                // Never restart on a stale failure, even if a notification
                // arrived while the local control request was in flight.
                failed = nil
                try await recoveryWait(.milliseconds(500))
                continue
            }
            guard refreshed else {
                if failed != network {
                    failed = network
                    try await recoveryWait(.seconds(1))
                    continue
                }
                logEvent(.warn, component: .network, "core could not refresh the network", attempt: attempt)
                if autoReconnect { reconnect(forceTransportRefresh: true) }
                return
            }
            if activeMode == .systemProxy {
                guard await reapplyProxy(attempt: attempt) else { return }
                guard !Task.isCancelled, connectionAttempt == attempt, isConnected else { return }
                if networkSnapshot() != network {
                    try await recoveryWait(.milliseconds(500))
                    continue
                }
            }
            lastNetwork = network
            logEvent(.info, component: .network, "refreshed routes, DNS and connections", attempt: attempt)
            if checkOnRestore {
                checkOnRestore = false
                beginWakeCheck()
            }
            return
        }
    }

    private func reapplyProxy(attempt: UUID) async -> Bool {
        let ports = self.ports
        let result = await Self.onTransport {
            SystemProxy.enable(socksPort: ports.socks, httpPort: ports.http)
        }
        guard !Task.isCancelled, connectionAttempt == attempt, isConnected else { return false }
        if case .failure(let error) = result {
            degradedReason = error.message
            if error.rolledBack == false {
                proxyRestoreError = error.rollbackError ?? error.message
            }
            lastFailure = FailureSnapshot(
                id: UUID(),
                timestamp: Date(),
                attemptID: AppLog.shortID(attempt),
                mode: activeMode,
                stage: "network-refresh",
                message: "could not re-apply system proxy",
                detail: error.message,
                interface: error.interface,
                service: error.service,
                selectionStrategy: error.strategy,
                rolledBack: error.rolledBack,
                rollbackError: error.rollbackError,
                recentLines: trailingLines(limit: 20)
            )
            dismissedFailureID = nil
            logEvent(.error, component: .proxy,
                          "could not re-apply system proxy after network change",
                          fields: [
                              ("stage", error.stage),
                              ("error", error.message),
                              ("interface", error.interface ?? "unavailable"),
                              ("strategy", error.strategy ?? "unavailable"),
                              ("rolled_back", error.rolledBack.map(String.init) ?? "unknown"),
                          ],
                          attempt: attempt)
            return false
        }
        degradedReason = nil
        return true
    }
}
#endif
