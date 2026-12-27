import Foundation
import Observation
import Network

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case failed(String)

    var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting:   return "Connecting…"
        case .connected:    return "Connected"
        case .failed(let m): return "Failed: \(m)"
        }
    }
}

#if os(macOS)
import AppKit
import SystemConfiguration
import VeilHelperKit

/// Top-level coordinator: owns the Veil Core process, the active transport mode
/// (system proxy or TUN), uptime tracking, and logs.
@MainActor
@Observable
final class ConnectionManager {
    private(set) var state: ConnectionState = .disconnected
    private(set) var activeServerID: UUID?
    private var pendingServer: ProxyConfig?
    var pendingServerID: UUID? { pendingServer?.id }
    var pendingServerName: String? { pendingServer?.name }
    @ObservationIgnored private var rememberPendingServer = false
    @ObservationIgnored private var selectorTask: Task<Void, Never>?
    private var selectorInFlight: UUID?

    // Inject only the loopback exchange. Tests exercise the actual scheduling,
    // validation, confirmation and persistence paths without a live core.
    @ObservationIgnored var moveSelector: @MainActor (ControlAPIClient, String) async throws -> String = { client, tag in
        try await client.select(tag, in: ProfileTags.defaultSelector)
        return try await client.selected(in: ProfileTags.defaultSelector)
    }
    @ObservationIgnored var locateCore: () -> URL? = { CoreBinary.locate("veil-core") }

    /// During a switch the current and destination servers are both in use.
    /// A selector group can send traffic to any one of its members.
    var protectedServerIDs: Set<UUID> {
        guard modeLocked else { return [] }
        var ids = Set([activeServerID, pendingServerID, selectorInFlight, settings.chainEntryServerID].compactMap { $0 })
        for group in settings.serverGroups + subscriptionGroups where ids.contains(group.id) {
            ids.formUnion(group.memberIDs)
        }
        return ids
    }
    private(set) var activeServerName: String = ""
    var logs: String = ""
    struct RunningCore: Equatable, Sendable {
        let name: String
        let binary: URL?
    }

    var runningCores: [RunningCore] {
        guard isConnected else { return [] }
        let binary = activeMode == .tun
            ? URL(fileURLWithPath: VeilHelperInfo.veilCorePath)
            : CoreBinary.locate("veil-core")
        return [RunningCore(name: "veil-core", binary: binary)]
    }

    /// Loopback Control API client for the running `veil-core`, or nil when disconnected.
    var controlClient: ControlAPIClient? {
        guard isConnected, let port = activeControlPort else { return nil }
        return ControlAPIClient(port: port, secret: controlSecret)
    }

    /// When the current connection came up. Views render the running clock
    /// from this with `Text(_:style: .timer)`, which the system redraws on its
    /// own — a one-second app timer republished the whole main window every
    /// tick, list and all, for as long as the tunnel was up.
    private(set) var connectedSince: Date?

    var mode: TunnelMode = .systemProxy
    var ports = InboundPorts()
    /// The ordered routing rules to apply on the next (re)connect.
    var routingRules: [RoutingRule] = []
    /// The routing the core that is actually running was built from.
    ///
    /// Only a difference against this means anything: "changes apply on the
    /// next reconnect" is a statement about the live configuration, and
    /// showing it merely because a connection exists tells the user a change
    /// is pending every time they open the routing panes.
    private(set) var appliedRouting: RoutingFingerprint?
    /// Veil Core log verbosity.
    var logLevel: LogLevel = .warning

    /// Auto-reconnect when the link silently dies (NAT/firewall idle timeout).
    var autoReconnect: Bool = true

    /// Everything the profile builder needs that lives in the store. Kept in
    /// sync by `applyStore`, because a profile is no longer built from one
    /// server — it is built from the whole list, the groups and the rules.
    var settings = AppSettings()
    var allServers: [ProxyConfig] = []
    /// Groups the subscriptions' panels declared, alongside the user's own.
    var subscriptionGroups: [ServerGroup] = []

    /// The store this connection reads its profile from. Held weakly and
    /// re-read on every connect, so a rule edited in a sheet takes effect on
    /// the next switch without every call site having to remember to push it.
    private weak var store: ServerStore?

    /// Post a macOS notification on connect / disconnect / reconnect events.
    var notifyOnConnect: Bool = false
    weak var loc: Loc?

    struct NativeCore: Sendable {
        let start: @Sendable (Data, Bool) throws -> Void
        let stop: @Sendable () -> Void
        /// Polls already know the running helper's version. A failed launch
        /// or a clear while disconnected may still have the older daemon.
        let snapshot: @Sendable (_ checkVersion: Bool) -> CoreLogSnapshot?

        var confirmStart: (@Sendable (ControlAPIClient, String) async -> Bool)? = nil

        static let live = Self(
            start: { data, reusing in
                if reusing {
                    try TunManager.reloadNativeCore(config: data)
                } else {
                    try TunManager.startNativeCore(config: data)
                }
            },
            stop: TunManager.stopNativeCore,
            snapshot: { checkVersion in
                guard !checkVersion || PrivilegedHelper.isReady else { return nil }
                return PrivilegedHelper.coreLogSnapshot()
            },
            confirmStart: { client, tag in await client.confirmsStart(tag) }
        )
    }

    let nativeCore: NativeCore
    private let localCore = CoreProcess()
    @ObservationIgnored private var startCheck: Task<Void, Never>?
    var activeMode: TunnelMode = .systemProxy
    private var transportStarted = false
    var connectionAttempt = UUID()
    var pendingStartupAttempt: UUID?
    var configurationIssue: String?
    // A selector change starts a new connection attempt but keeps the process.
    private var localProcessAttempt: UUID?
    /// Token the local control API is protected with. Random per launch: it is
    /// never persisted, and nothing outside this process needs it to survive a
    /// restart.
    private var controlSecret = UUID().uuidString
    /// Held while a connection is up so App Nap leaves the app — and the cores
    /// it runs as children — alone once the window is closed to the menu bar.
    /// A napped app's timers and pipes are throttled, and with them the
    /// watchdog, the recovery after wake and the system-proxy core's output.
    private var activity: NSObjectProtocol?

    /// Network path monitoring and recovery after sleep / network changes.
    var networkMonitor: NWPathMonitor?
    var dnsMonitor: SCDynamicStore?
    var lastNetwork: PhysicalInterface.Snapshot?
    var networkRecoveryTask: Task<Void, Never>?
    @ObservationIgnored var networkSnapshot: () -> PhysicalInterface.Snapshot = { PhysicalInterface.snapshot() }
    @ObservationIgnored var refreshNetwork: @MainActor (ControlAPIClient) async -> Bool = { await $0.notifyNetworkChanged() }
    @ObservationIgnored var recoveryWait: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var sleepObserver: NSObjectProtocol?
    var wakeObserver: NSObjectProtocol?
    var isNetworkSatisfied: Bool = true
    var isSleeping: Bool = false

    // Opt-in Northwake verification is event-driven. The ordinary core
    // watchdog never initiates an external HTTPS request.
    var wakeCheckStatus: WakeCheckStatus = .idle
    var wakeCheckedAt: Date?
    @ObservationIgnored var wakeCheckTask: Task<Void, Never>?
    @ObservationIgnored var checkOnRestore = false
    var observedInitialPath = false
    @ObservationIgnored var wakeProbe = WakeProbe()
    @ObservationIgnored var wakeDefaults = UserDefaults.standard

    var canCheckTunnel: Bool { tunnelReadyForProbe && wakeCheckStatus != .checking }

    var tunnelReadyForProbe: Bool {
        tunActive && mode == .tun && isNetworkSatisfied && !isSleeping
            && !isReconnecting && pendingServerID == nil && activeServer != nil
            && (store?.settings.mode ?? mode) == .tun
    }

    /// The server we're currently connected to, kept so the watchdog can
    /// transparently restart the tunnel without user input.
    var activeServer: ProxyConfig?
    /// Id → outbound tag for everything the running configuration can be
    /// switched to. A switch to one of them is a selector move, not a restart.
    private var activeSelectableTargets: [UUID: String] = [:]
    // Reconciliation can preserve IDs while replacing addresses, credentials
    // or group members. Keep a copy-on-write snapshot of the installed graph.
    @ObservationIgnored private var installedServers: [ProxyConfig] = []
    @ObservationIgnored private var installedGroups: [ServerGroup] = []
    /// Settings outside RoutingFingerprint can also change the core's graph
    /// or its listeners. A selector PUT cannot apply any of these.
    private struct RuntimeOptions: Equatable {
        let socks, http, mtu: Int
        let controlPort: Int?
        let strategy: BalancerStrategy
        let logLevel: LogLevel
        let communityRules: [RoutingRule]

        init(_ settings: AppSettings, _ ports: InboundPorts) {
            socks = ports.socks
            http = ports.http
            mtu = settings.tunnelMTU
            controlPort = settings.clashAPIEnabled ? settings.controlAPIPort : nil
            strategy = settings.balancerStrategy
            logLevel = settings.logLevel
            communityRules = CommunityListManager.rules(for: settings)
        }
    }
    @ObservationIgnored private var installedOptions: RuntimeOptions?
    /// Loopback port of the running core's control API, or nil when no profile
    /// is up.
    private var activeControlPort: Int?
    var watchdogTask: Task<Void, Never>?
    /// Core output waiting to be shown, and the task that will show it.
    var pendingLog = ""
    var logFlushTask: Task<Void, Never>?

    /// Pulls the root-owned core log into the app's log while TUN mode is up
    /// and someone is looking at it.
    var coreLogTask: Task<Void, Never>?
    /// How many log panes are on screen. The helper's log is only fetched
    /// while this is non-zero: every fetch is an XPC round trip into a root
    /// process, and nobody reads a log with the window closed.
    var logViewers = 0
    var logCursor: CoreLogSnapshot.Cursor?
    var awaitingLogBoundary = false
    var needsLogBaseline = false
    var logClearGeneration: UInt64 = 0

    /// When the current connect attempt began, for the "ready in Ns" log line.
    private var connectStarted: Date?

    /// True while a watchdog-driven reconnect is in flight, so the UI doesn't
    /// flicker through .connecting and the uptime clock isn't reset.
    var isReconnecting = false

    init(nativeCore: NativeCore = .live, monitorNetwork: Bool = true) {
        self.nativeCore = nativeCore
        localCore.onLog = { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
        if monitorNetwork { setupNetworkMonitoring() }
    }

    private func monitorLocalCoreExit(attempt: UUID) {
        localProcessAttempt = attempt
        localCore.onExit = { [weak self] code in
            Task { @MainActor in
                guard let self, self.localProcessAttempt == attempt,
                      self.state == .connected || self.state == .connecting else { return }
                if self.isConnected, self.autoReconnect, self.activeServer != nil {
                    self.logEvent(.warn, component: .core, "core exited — reconnecting",
                                  fields: [("code", String(code))], attempt: attempt)
                    self.reconnect()
                    if let issue = self.configurationIssue {
                        self.fail(issue, stage: "core-exit")
                    }
                } else {
                    self.fail("core exited (code \(code))", stage: "core-exit",
                              detail: "exit=\(code)")
                }
            }
        }
    }

    /// Bounded snapshot of the most recent connection, proxy, or refresh failure.
    /// Kept for the current app session even across retries and noisy core output,
    /// and cleared only when the user explicitly clears logs & diagnostics.
    struct FailureSnapshot: Sendable, Equatable, Identifiable {
        let id: UUID
        let timestamp: Date
        let attemptID: String
        let mode: TunnelMode
        let stage: String
        let message: String
        let detail: String?
        let interface: String?
        let service: String?
        let selectionStrategy: String?
        let rolledBack: Bool?
        let rollbackError: String?
        let recentLines: [String]
    }

    static let maxLifecycleEvents = 100
    static let maxPendingLogBytes = 64_000
    static let trimmedPendingLogBytes = 32_000
    static let maxLogBytes = 64_000
    static let trimmedLogBytes = 48_000

    var lastFailure: FailureSnapshot?
    var dismissedFailureID: UUID?
    var lifecycleEvents: [String] = []
    var droppedLifecycleEvents: Int = 0
    /// Non-nil while connected if a network-change proxy re-apply failed.
    var degradedReason: String?
    /// Non-nil if restoring saved proxy settings after a crash/failure failed.
    var proxyRestoreError: String?
    private(set) var isRestoringProxy = false

    /// Whether the recovered previous-failure notice should remain visible.
    var visiblePreviousFailure: FailureSnapshot? {
        guard isConnected, degradedReason == nil,
              let failure = lastFailure,
              dismissedFailureID != failure.id else { return nil }
        return failure
    }

    func dismissPreviousFailure() {
        dismissedFailureID = lastFailure?.id
    }

    func setProxyRestoreError(_ message: String?) {
        proxyRestoreError = message
    }

    func retryRestoreProxySettings() {
        guard !isRestoringProxy else { return }
        isRestoringProxy = true
        Self.enqueueTransport {
            SystemProxy.restoreAfterCrashDetailed()
        } completion: { [weak self] errors in
            guard let self else { return }
            self.isRestoringProxy = false
            if errors.isEmpty {
                self.proxyRestoreError = nil
                self.logEvent(.info, component: .proxy, "restored saved system proxy settings")
            } else {
                let summary = errors.map(\.message).joined(separator: " | ")
                self.proxyRestoreError = summary
                self.logEvent(.error, component: .proxy, "could not restore system proxy settings",
                              fields: [("error", summary)])
            }
        }
    }

    /// True when the connection is active or attempting to run, regardless of
    /// whether the system proxy became degraded after a network change.
    var isConnected: Bool { state == .connected }
    var modeLocked: Bool { isConnected || state == .connecting }
    var tunActive: Bool { isConnected && activeMode == .tun }

    /// True when the routing has been edited since the running core was
    /// started, so a reconnect would change where traffic goes.
    func hasUnappliedRouting(_ settings: AppSettings) -> Bool {
        guard let appliedRouting else { return false }
        return appliedRouting != settings.routingFingerprint
    }

    /// Recovery must never rewrite the user's remembered server.
    func connect(to server: ProxyConfig, forceTransportRefresh: Bool = false) {
        _ = beginConnect(to: server, forceTransportRefresh: forceTransportRefresh, remember: false)
    }

    /// True means accepted. Only a confirmed start or selector read-back
    /// commits a new selection. The separate login pin is never changed.
    @discardableResult
    func connectAndRemember(to server: ProxyConfig) -> Bool {
        beginConnect(to: server, forceTransportRefresh: false, remember: true)
    }

    private func beginConnect(to server: ProxyConfig, forceTransportRefresh: Bool, remember: Bool) -> Bool {
        pendingStartupAttempt = nil
        var candidate = store?.settings ?? settings
        candidate.serverGroups.append(contentsOf: store?.declaredGroups ?? subscriptionGroups)
        do {
            if remember, let store, store.server(withID: server.id) != server {
                throw VeilCoreProfileBuilder.RouteTargetError.missingServer
            }
            try VeilCoreProfileBuilder.validateRouteTargets(
                allServers: store?.allServers ?? allServers, settings: candidate)
        } catch {
            rejectConfiguration(error)
            return false
        }
        if let store { applyStore(store) }
        if !isReconnecting, !forceTransportRefresh, canSelectInsteadOfRestart(server) {
            accept(server, remember: remember)
            if networkRecoveryTask != nil {
                networkRecoveryTask?.cancel()
                networkRecoveryTask = nil
                scheduleNetworkRefresh()
            }
            selectInsteadOfRestart()
            return true
        }
        return connectWithProfile(to: server, forceTransportRefresh: forceTransportRefresh, remember: remember)
    }

    private func accept(_ server: ProxyConfig, remember: Bool) {
        configurationIssue = nil
        if wakeCheckStatus != .reconnecting || !isReconnecting { cancelWakeCheck() }
        connectionAttempt = UUID()
        pendingServer = server
        rememberPendingServer = remember
    }

    private func markActive(_ server: ProxyConfig) {
        activeServer = server
        activeServerID = server.id
        activeServerName = server.name
    }

    private func confirm(_ server: ProxyConfig) {
        let remember = rememberPendingServer
        rememberPendingServer = false
        pendingServer = nil
        markActive(server)
        // A refresh may have deleted or replaced this identity during startup.
        if remember, let store, store.server(withID: server.id) == server {
            store.select(server.id)
        }
    }

    // MARK: - Switching by selection

    private func canSelectInsteadOfRestart(_ server: ProxyConfig) -> Bool {
        guard isConnected, activeMode == mode, activeControlPort != nil,
              appliedRouting == settings.routingFingerprint,
              installedOptions == RuntimeOptions(settings, ports),
              activeSelectableTargets[server.id] != nil, installedServers == allServers,
              installedGroups == subscriptionGroups else { return false }
        let installed = installedServers.first { $0.id == server.id } ?? activeServer
        return installed == server
    }

    /// One writer per running core. A newer click replaces the queued target,
    /// but cannot race a PUT already in flight. A fresh core gets a new secret.
    private func selectInsteadOfRestart() {
        guard selectorTask == nil, let client = controlClient else { return }
        selectorTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.isConnected,
                  let server = self.pendingServer, let tag = self.activeSelectableTargets[server.id] {
                // A subscription or policy edit may have overtaken a queued
                // request. Revalidate it before sending anything to the core.
                if let store = self.store {
                    self.applyStore(store)
                    if store.server(withID: server.id) != server || !self.canSelectInsteadOfRestart(server) {
                        let remember = self.rememberPendingServer
                        self.clearPending()
                        _ = self.beginConnect(to: server, forceTransportRefresh: false, remember: remember)
                        return
                    }
                }
                let attempt = self.connectionAttempt
                self.selectorInFlight = server.id
                self.logEvent(.info, component: .connection, "switching server via selector", attempt: attempt)
                let selected = try? await self.moveSelector(client, tag)
                guard !Task.isCancelled, self.isConnected else { return }
                self.selectorInFlight = nil
                // A failed exchange can include a late write. Replace that core
                // before trying the latest request instead of issuing another PUT.
                if selected == tag {
                    if self.connectionAttempt != attempt {
                        // B now carries traffic even if C is queued. Protect
                        // it, without committing a superseded user choice.
                        self.markActive(server)
                        continue
                    }
                    self.selectorTask = nil
                    self.confirm(server)
                    self.logEvent(.info, component: .connection, "switched server", attempt: attempt)
                } else if let selected, let current = self.activeServerID,
                          selected == self.activeSelectableTargets[current] {
                    if self.connectionAttempt != attempt { continue }
                    self.clearPending()
                    let message = "The core kept the previous server."
                    self.configurationIssue = self.loc?.northwake(message, "Ядро оставило прежний сервер.") ?? message
                    self.logEvent(.warn, component: .connection, message, attempt: attempt)
                } else {
                    self.restartAfterUnconfirmedSelection()
                }
                return
            }
        }
    }

    /// A recovery event during a switch must not silently revert the pending
    /// request to the old active server. Restart with the latest requested ID.
    func resumePendingSwitch() -> Bool {
        guard isConnected, pendingServer != nil else { return false }
        restartAfterUnconfirmedSelection()
        return true
    }

    private func restartAfterUnconfirmedSelection() {
        guard let latest = pendingServer else { return }
        let remember = rememberPendingServer
        logEvent(.warn, component: .connection, "unconfirmed switch — restarting core", attempt: connectionAttempt)
        // Re-check the current graph before a cold retry. If even that is
        // invalid, the old route is unknown and must not be reported as live.
        if !beginConnect(to: latest, forceTransportRefresh: true, remember: remember), isConnected {
            fail(configurationIssue ?? "The active route could not be verified.", stage: "selector")
        }
    }

    private func clearPending() {
        startCheck?.cancel()
        startCheck = nil
        selectorTask?.cancel()
        selectorTask = nil
        selectorInFlight = nil
        pendingServer = nil
        rememberPendingServer = false
    }

    private func clearActiveProfile() {
        clearPending()
        activeServer = nil
        activeServerID = nil
        activeServerName = ""
        appliedRouting = nil
        activeSelectableTargets = [:]
        installedServers = []
        installedGroups = []
        installedOptions = nil
        activeControlPort = nil
    }

    /// Re-reads the routing out of the store and relaunches the core with it.
    ///
    /// Edited rules otherwise reach the connection on the next connect, which
    /// is correct but reads as "the rule did nothing" while the old graph is
    /// still live.
    func reconnectForRoutingChange() {
        guard isConnected, store != nil else { return }
        reconnect()
    }

    /// Binds the store and takes a first copy of its settings.
    func bind(_ store: ServerStore) {
        self.store = store
        applyStore(store)
    }

    /// Copies the parts of the store the connection needs. Called on every
    /// connect, so a rule edited in a sheet applies on the next switch.
    func applyStore(_ store: ServerStore) {
        settings = store.settings
        allServers = store.allServers
        subscriptionGroups = store.declaredGroups
        mode = store.settings.mode
        logLevel = store.settings.logLevel
        ports.socks = store.settings.socksPort
        ports.http = store.settings.httpPort
        routingRules = store.settings.effectiveRoutingRules
        notifyOnConnect = store.settings.notifyOnConnect
    }

    private func rejectConfiguration(_ error: Error) {
        let issue: String
        if let target = error as? VeilCoreProfileBuilder.RouteTargetError {
            let russian: String
            switch target {
            case .missingServer:
                russian = "Сервер из правила маршрутизации недоступен. Выберите другой сервер или отключите правило."
            case .missingGroup:
                russian = "Указанная в правиле группа недоступна или пуста. Обновите группу или отключите правило."
            case .missingSelection:
                russian = "Выбранный в группе сервер недоступен. Выберите другой сервер или отключите правило."
            case .unsupportedDNSDetour:
                russian = "На Mac нельзя направить DNS через отдельный сервер или группу. Уберите этот маршрут DNS."
            }
            issue = loc?.northwake(target.localizedDescription, russian) ?? target.localizedDescription
        } else {
            issue = loc?.northwake("Could not prepare the new profile.", "Не удалось подготовить новый профиль.")
                ?? "Could not prepare the new profile."
        }
        isReconnecting = false
        if wakeCheckStatus == .reconnecting { wakeCheckStatus = .failed }
        if isConnected || state == .connecting {
            configurationIssue = issue
            logEvent(.warn, component: .connection, issue, attempt: connectionAttempt)
        } else {
            fail(issue, stage: "configuration")
        }
    }

    // MARK: - Profile path (veil-core owns routing and TUN)

    /// Builds the unified `veil-core` configuration and runs it.
    ///
    /// In TUN mode `VeilHelper` runs `veil-core` as root so it can open `utun`
    /// and match process names via Darwin `libproc`. In system-proxy mode the
    /// same `veil-core` binary runs as the user behind local SOCKS/HTTP inbounds.
    private func connectWithProfile(to server: ProxyConfig, forceTransportRefresh: Bool, remember: Bool) -> Bool {
        let binary = mode == .systemProxy ? locateCore() : nil
        if mode == .systemProxy, binary == nil {
            rejectConfiguration(CocoaError(.fileNoSuchFile))
            return false
        }
        let keepTransport = isConnected && activeMode == mode && !forceTransportRefresh
            && (mode == .tun || (installedOptions?.socks == ports.socks && installedOptions?.http == ports.http))
        let data: Data
        let secret = UUID().uuidString
        do {
            let controlPort = settings.clashAPIEnabled
                ? settings.controlAPIPort
                : (PortAllocator.free(count: 1, from: 9091).first ?? settings.controlAPIPort)
            var targets: [UUID: String] = [:]
            for candidate in allServers where VeilCoreProfileBuilder.supports(candidate) {
                targets[candidate.id] = ProfileTags.server(candidate.id)
            }
            targets[server.id] = ProfileTags.server(server.id)
            var profileSettings = settings
            profileSettings.serverGroups.append(contentsOf: subscriptionGroups)
            data = try VeilCoreProfileBuilder.jsonData(
                active: server,
                allServers: allServers,
                settings: profileSettings,
                ports: ports,
                includeTun: mode == .tun,
                controlPort: controlPort,
                controlSecret: secret,
                geoDir: GeoAssetManager.shared.directory.path)
            clearPending()
            accept(server, remember: remember)
            controlSecret = secret
            activeControlPort = controlPort
            installedOptions = RuntimeOptions(settings, ports)
            activeSelectableTargets = targets
            installedServers = allServers
            installedGroups = subscriptionGroups
            appliedRouting = settings.routingFingerprint
        } catch {
            rejectConfiguration(error)
            return false
        }

        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        stopWatchdog()
        activeServer = nil
        activeServerID = nil
        activeServerName = ""
        if !keepTransport { teardownTransport() }
        stopCoreLogPump()
        localProcessAttempt = nil
        let outgoing = localCore.beginStop()

        let attempt = connectionAttempt
        connectStarted = Date()
        state = .connecting
        degradedReason = nil
        if !isReconnecting { logs = ""; pendingLog = "" }
        logEvent(.info, component: .connection,
                 keepTransport ? "switching connection" : "starting connection",
                 fields: [("mode", mode.rawValue), ("core", "veil-core")],
                 attempt: attempt)
        if !server.carriesEverything {
            logEvent(.warn, component: .connection,
                     "node only carries restricted allowed IPs",
                     fields: [("allowed_ips", server.effectiveAllowedIPs.joined(separator: ","))],
                     attempt: attempt)
        }
        if mode == .tun && !settings.dns.enabled {
            logEvent(.warn, component: .network,
                     "DNS handling is off; names use the network's own resolver",
                     attempt: attempt)
        }

        switch mode {
        case .tun:
            startProfileInHelper(data, serverID: server.id, reusing: keepTransport, outgoing: outgoing)
        case .systemProxy:
            guard let binary else { return false } // checked before teardown
            startLocalCore(data, binary: binary, server: server, mode: .systemProxy,
                           reusing: keepTransport, outgoing: outgoing)
        }
        return true
    }

    /// Queue the request before returning to the caller so a subsequent
    /// disconnect queues teardown behind it.
    private func startProfileInHelper(_ data: Data, serverID: UUID, reusing: Bool,
                                      outgoing: CoreProcess.ExitWait?) {
        let attempt = connectionAttempt
        let core = nativeCore
        let generation = logClearGeneration
        registerTransport(mode: .tun)
        Self.enqueueTransport {
            let beforeStart = reusing ? nil : core.snapshot(false)?.cursor
            do {
                guard outgoing?.waitForExit() ?? true else { throw CoreProcess.LaunchError.previousStillRunning }
                try core.start(data, reusing)
                return (Result<Void, Error>.success(()), beforeStart, Optional<CoreLogSnapshot>.none)
            } catch {
                return (.failure(error), beforeStart, core.snapshot(true))
            }
        } completion: { [weak self] outcome in
            guard let self, self.isConnecting(attempt) else { return }
            let (result, beforeStart, tail) = outcome
            switch result {
            case .success:
                if let beforeStart, self.logClearGeneration == generation, !self.needsLogBaseline {
                    // Skip stale lines left in the persistent helper log from earlier
                    // sessions so a fresh TUN connection only shows its own core output.
                    self.logCursor = beforeStart
                }
                self.startCheck = Task { [weak self] in
                    guard let self, self.isConnecting(attempt), let port = self.activeControlPort else { return }
                    let client = ControlAPIClient(port: port, secret: self.controlSecret)
                    let matches = await core.confirmStart?(client, ProfileTags.server(serverID)) ?? true
                    guard !Task.isCancelled, self.isConnecting(attempt) else { return }
                    self.startCheck = nil
                    guard matches else {
                        self.fail("The tunnel did not confirm the requested server.", stage: "tun-health")
                        return
                    }
                    self.finishConnect(serverID: serverID, mode: .tun)
                    self.logEvent(.info, component: .helper, "tunnel up (veil-core owns the interface)",
                                  attempt: attempt)
                    self.updateCoreLogPump()
                }
            case .failure(let error):
                guard self.logClearGeneration == generation else {
                    // An error may itself contain lines from before Clear.
                    self.fail("The routing core failed to start.", stage: "tun")
                    return
                }
                if let beforeStart, self.logCursor == nil, !self.needsLogBaseline {
                    self.logCursor = beforeStart
                }
                if let tail { self.emitCoreLog(tail) }
                self.fail(error.localizedDescription, stage: "tun")
            }
        }
    }

    private func startLocalCore(_ data: Data, binary: URL,
                                server: ProxyConfig, mode: TunnelMode,
                                reusing: Bool, outgoing: CoreProcess.ExitWait?) {
        let attempt = connectionAttempt
        let ports = ports
        // A teardown may still hold the ports. Wait off the main actor and
        // check that this attempt is still current before launching the core.
        Self.enqueueTransport { outgoing?.waitForExit() ?? true } completion: { [weak self] exited in
            guard let self, self.isConnecting(attempt) else { return }
            guard exited else {
                self.fail("Previous core did not stop in time.", stage: "core-stop")
                return
            }
            self.monitorLocalCoreExit(attempt: attempt)
            do {
                try self.localCore.start(configData: data, binary: binary)
            } catch {
                self.fail(error.localizedDescription, stage: "core-start")
                return
            }

            self.startCheck = Task { [weak self] in
                guard let self, self.isConnecting(attempt), let port = self.activeControlPort else { return }
                let client = ControlAPIClient(port: port, secret: self.controlSecret)
                let ready = await client.confirmsStart(ProfileTags.server(server.id))
                guard !Task.isCancelled, self.isConnecting(attempt), self.localCore.isRunning else { return }
                self.startCheck = nil
                guard ready else {
                    self.localCore.stop()
                    self.fail("the core did not start listening", stage: "core-health")
                    return
                }
                self.bringUpTransport(mode: mode, ports: ports, server: server,
                                      reusing: reusing)
            }
        }
    }

    private func isConnecting(_ attempt: UUID) -> Bool {
        connectionAttempt == attempt && state == .connecting
    }

    private func registerTransport(mode: TunnelMode) {
        activeMode = mode
        transportStarted = true
    }

    private func bringUpTransport(mode: TunnelMode, ports: InboundPorts, server: ProxyConfig,
                                  reusing: Bool) {
        let attempt = connectionAttempt
        registerTransport(mode: mode)
        switch mode {
        case .systemProxy:
            if reusing {
                finishConnect(serverID: server.id, mode: mode)
                return
            }
            Self.enqueueTransport {
                SystemProxy.enable(socksPort: ports.socks, httpPort: ports.http)
            } completion: { [weak self] result in
                guard let self, self.isConnecting(attempt) else { return }
                switch result {
                case .success:
                    self.finishConnect(serverID: server.id, mode: mode)
                    self.logEvent(.info, component: .proxy, "system proxy enabled",
                                  fields: [("socks", String(ports.socks)), ("http", String(ports.http))],
                                  attempt: attempt)
                case .failure(let error):
                    self.localCore.stop()
                    if error.rolledBack == false {
                        self.proxyRestoreError = error.rollbackError ?? error.message
                    }
                    self.logEvent(.error, component: .proxy, "system proxy failed",
                                  fields: [
                                      ("stage", error.stage),
                                      ("error", error.message),
                                      ("interface", error.interface ?? "unavailable"),
                                      ("strategy", error.strategy ?? "unavailable"),
                                      ("rolled_back", error.rolledBack.map(String.init) ?? "unknown"),
                                  ],
                                  attempt: attempt)
                    self.fail("could not set system proxy",
                              stage: error.stage,
                              detail: error.message,
                              interface: error.interface,
                              service: error.service,
                              selectionStrategy: error.strategy,
                              rolledBack: error.rolledBack,
                              rollbackError: error.rollbackError)
                }
            }
        case .tun:
            break
        }
    }

    private func finishConnect(serverID: UUID, mode: TunnelMode) {
        if let started = connectStarted {
            let durationMs = max(0, Int(Date().timeIntervalSince(started) * 1000))
            logEvent(.info, component: .connection, "ready",
                     fields: [("duration_ms", String(durationMs))],
                     attempt: connectionAttempt)
            connectStarted = nil
        }
        let wasReconnecting = isReconnecting
        guard let server = pendingServer, server.id == serverID else { return }
        confirm(server)
        activeMode = mode
        state = .connected
        if wakeCheckStatus == .reconnecting { wakeCheckStatus = .idle }
        degradedReason = nil
        isReconnecting = false
        if connectedSince == nil { connectedSince = Date() }
        holdActivity(ownsChildCore)
        startWatchdog()
        lastNetwork = networkSnapshot()
        if tunActive, lastNetwork?.device == nil { scheduleNetworkRefresh(force: true) }
        if notifyOnConnect {
            let titleKey = wasReconnecting ? "Reconnected" : "Connected"
            NotificationManager.notify(
                title: loc?(titleKey) ?? titleKey,
                body: activeServerName)
        }
    }

    func disconnect() {
        pendingStartupAttempt = nil
        configurationIssue = nil
        isReconnecting = false
        cancelWakeCheck()
        connectionAttempt = UUID()
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        lastNetwork = nil
        let wasConnected = (state == .connected)
        let name = activeServerName
        stopWatchdog()
        stopCoreLogPump()
        clearActiveProfile()
        teardownTransport()
        localProcessAttempt = nil
        localCore.stop()
        degradedReason = nil
        state = .disconnected
        stopUptime()
        logEvent(.info, component: .connection, "disconnected", attempt: connectionAttempt)
        holdActivity(false)
        if notifyOnConnect && wasConnected {
            NotificationManager.notify(
                title: loc?("Disconnected") ?? "Disconnected",
                body: name)
        }
    }

    private func teardownTransport() {
        guard transportStarted else { return }
        transportStarted = false
        let mode = activeMode
        let core = nativeCore
        Self.transportQueue.async { [weak self] in
            switch mode {
            case .systemProxy:
                let errors = SystemProxy.disableDetailed()
                if !errors.isEmpty {
                    let summary = errors.map(\.message).joined(separator: " | ")
                    Task { @MainActor [weak self] in
                        self?.proxyRestoreError = summary
                        self?.logEvent(.warn, component: .proxy, "could not disable system proxy",
                                       fields: [("error", summary)])
                    }
                }
            case .tun:
                core.stop()
            }
        }
    }

    // MARK: - Transport queue

    /// Every change to the system proxy or to the helper's tunnel runs here,
    /// one at a time and in the order it was asked for. They are subprocesses
    /// and XPC calls that can take seconds; run from unordered detached tasks,
    /// a quick disconnect-then-connect could land the "off" after the "on".
    nonisolated static let transportQueue = DispatchQueue(label: "io.github.eg5or.northwake.mac.transport",
                                                          qos: .userInitiated)

    nonisolated static func enqueueTransport<T: Sendable>(
        _ work: @escaping @Sendable () -> T,
        completion: @escaping @MainActor @Sendable (T) -> Void
    ) {
        transportQueue.async {
            let result = work()
            Task { @MainActor in completion(result) }
        }
    }

    nonisolated static func onTransport<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            transportQueue.async { continuation.resume(returning: work()) }
        }
    }

    /// Blocks until every queued transport change has run. Quitting calls this,
    /// so the proxy settings and routes are restored before the process exits.
    nonisolated static func waitForTransport() {
        transportQueue.sync {}
    }

    // MARK: - App Nap

    /// True while this process directly owns a running child core process.
    /// In TUN mode `veil-core` lives inside `VeilHelper`, so the GUI can safely App Nap.
    private var ownsChildCore: Bool {
        activeMode != .tun
    }

    private func holdActivity(_ hold: Bool) {
        if hold, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Northwake is carrying a VPN connection")
        } else if !hold, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
    }

    private func fail(_ message: String,
                      stage: String = "connection",
                      detail: String? = nil,
                      interface: String? = nil,
                      service: String? = nil,
                      selectionStrategy: String? = nil,
                      rolledBack: Bool? = nil,
                      rollbackError: String? = nil) {
        let attempt = connectionAttempt
        let snapshot = FailureSnapshot(
            id: UUID(),
            timestamp: Date(),
            attemptID: AppLog.shortID(attempt),
            mode: mode,
            stage: stage,
            message: message,
            detail: detail,
            interface: interface,
            service: service,
            selectionStrategy: selectionStrategy,
            rolledBack: rolledBack,
            rollbackError: rollbackError,
            recentLines: trailingLines(limit: 20)
        )
        lastFailure = snapshot
        dismissedFailureID = nil
        degradedReason = nil
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        stopWatchdog()
        clearActiveProfile()
        localProcessAttempt = nil
        localCore.beginStop()
        teardownTransport()
        stopCoreLogPump()
        isReconnecting = false
        state = .failed(message)
        if wakeCheckStatus == .reconnecting { wakeCheckStatus = .failed }
        var fields: [(String, String)] = [("stage", stage)]
        if let detail, !detail.isEmpty { fields.append(("detail", detail)) }
        logEvent(.error, component: .connection, message, fields: fields, attempt: attempt)
        stopUptime()
        holdActivity(false)
    }

    // MARK: - Uptime

    private func stopUptime() {
        connectedSince = nil
    }
}
#endif
