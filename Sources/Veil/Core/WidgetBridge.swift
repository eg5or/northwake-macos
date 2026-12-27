#if os(macOS)
import AppKit
import Foundation
import Observation
import VeilWidgetShared
import WidgetKit

/// Bridges live app state (`ServerStore`, `ConnectionManager`, `PingTester`)
/// to the macOS Desktop Widget extension (`VeilWidgets.appex`) and executes
/// interactive widget commands silently in the background.
@MainActor
final class WidgetBridge {
    private weak var store: ServerStore?
    private weak var connection: ConnectionManager?
    private weak var pinger: PingTester?

    private var lastPublished: WidgetSnapshot?
    private var debounceTask: Task<Void, Never>?
    private var isObserving = false

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(WidgetShared.commandNotificationName as CFString),
            nil
        )
    }

    nonisolated static func isWidgetURL(_ url: URL) -> Bool {
        WidgetCommand(url: url) != nil
    }

    func start(store: ServerStore, connection: ConnectionManager, pinger: PingTester) {
        guard !isObserving else { return }
        self.store = store
        self.connection = connection
        self.pinger = pinger
        self.isObserving = true

        registerDarwinObserver()
        publishNow()
        consumePendingCommand()
        scheduleObservation()
    }

    func handleURL(_ url: URL) {
        guard let command = WidgetCommand(url: url) else { return }
        execute(command)
    }

    // MARK: - Observation -> Snapshot

    private func scheduleObservation() {
        guard isObserving else { return }
        withObservationTracking {
            guard let store, let connection, let pinger else { return }
            _ = connection.state
            _ = connection.pendingStartupAttempt
            _ = connection.connectionAttempt
            _ = connection.activeServerID
            _ = connection.pendingServerID
            _ = connection.activeServerName
            _ = connection.mode
            _ = connection.activeMode
            _ = connection.connectedSince
            _ = store.selectedServerID
            _ = store.subscriptions
            _ = store.settings.mode
            _ = store.settings.nodeAnnotations
            _ = pinger.results
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.scheduleDebouncedPublish()
                self.scheduleObservation()
            }
        }
    }

    private func scheduleDebouncedPublish() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.publishNow()
        }
    }

    func publishNow() {
        guard let store, let connection, let pinger else { return }
        let snapshot = buildSnapshot(store: store, connection: connection, pinger: pinger)
        // Skip redundant disk writes & WidgetKit reloads when nothing visible changed.
        if let prev = lastPublished,
           prev.isConnected == snapshot.isConnected,
           prev.isConnecting == snapshot.isConnecting,
           prev.modeLabel == snapshot.modeLabel,
           prev.activeServerID == snapshot.activeServerID,
           prev.activeServerName == snapshot.activeServerName,
           prev.activeServerFlag == snapshot.activeServerFlag,
           prev.activePingMs == snapshot.activePingMs,
           prev.connectedSince == snapshot.connectedSince,
           prev.totalServers == snapshot.totalServers,
           prev.servers == snapshot.servers {
            return
        }
        lastPublished = snapshot
        WidgetShared.saveSnapshot(snapshot)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetShared.widgetKind)
    }

    private func routableServers(in store: ServerStore) -> [ProxyConfig] {
        store.allServers.filter { server in
            // Skip hidden servers and non-routable notice rows.
            if store.settings.nodeAnnotations[server.id]?.hidden == true { return false }
            return !server.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && server.port > 0
        }
    }

    private func displayedID(in store: ServerStore, connection: ConnectionManager) -> UUID? {
        if connection.waitingForAutoConnect {
            return NorthwakeStartup.capture(store, connection).targetID
        }
        return Self.displayedID(state: connection.state, active: connection.activeServerID,
                                pending: connection.pendingServerID, selected: store.selectedServerID)
    }

    static func displayedID(state: ConnectionState, active: UUID?, pending: UUID?, selected: UUID?) -> UUID? {
        switch state {
        case .connected: return active
        case .connecting: return pending
        case .disconnected, .failed: return selected
        }
    }

    private func buildSnapshot(store: ServerStore,
                               connection: ConnectionManager,
                               pinger: PingTester) -> WidgetSnapshot {
        let activeID = displayedID(in: store, connection: connection)
        let all = routableServers(in: store)

        let activeServer = connection.isConnected ? connection.activeServer : store.server(withID: activeID)
        let activeResolvedID = activeServer?.id
        let activePing: Int? = activeResolvedID.flatMap { pinger.latency(for: $0) ?? nil }
        let (activeFlag, activeDisplayName) = activeServer.map { splitFlagAndName($0, store: store) }
            ?? ("", "No server selected")

        // Build quick-switch list (up to 6): active server first, then fastest pinged, then remaining.
        let sorted = all.sorted { a, b in
            if a.id == activeResolvedID { return true }
            if b.id == activeResolvedID { return false }
            let la = (pinger.latency(for: a.id) ?? nil) ?? Int.max
            let lb = (pinger.latency(for: b.id) ?? nil) ?? Int.max
            if la != lb { return la < lb }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let quickItems: [WidgetSnapshot.ServerItem] = sorted.prefix(6).map { server in
            let (flag, cleanName) = splitFlagAndName(server, store: store)
            let ping: Int? = pinger.latency(for: server.id) ?? nil
            return WidgetSnapshot.ServerItem(
                id: server.id.uuidString,
                name: cleanName,
                flag: flag,
                protocolLabel: server.proto.rawValue.uppercased(),
                pingMs: ping,
                isSelected: server.id == activeResolvedID
            )
        }

        let modeLabel = (connection.isConnected ? connection.activeMode : store.settings.mode) == .tun
            ? "TUN" : "Proxy"

        return WidgetSnapshot(
            isConnected: connection.isConnected,
            isConnecting: connection.state == .connecting || connection.waitingForAutoConnect,
            modeLabel: modeLabel,
            activeServerID: activeResolvedID?.uuidString,
            activeServerName: activeDisplayName,
            activeServerFlag: activeFlag,
            activePingMs: activePing,
            connectedSince: connection.isConnected ? connection.connectedSince : nil,
            totalServers: all.count,
            servers: quickItems,
            updatedAt: Date()
        )
    }

    private func splitFlagAndName(_ server: ProxyConfig, store: ServerStore) -> (flag: String, name: String) {
        let annotation = store.annotation(for: server.id)
        let rawName = annotation.nameOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (rawName?.isEmpty == false ? rawName! : server.name)
        let nameCountry = NodeFacets.country(in: displayName, proto: server.proto)
        let code = annotation.exitCountry ?? nameCountry
        let flag = code.map { NodeFacets.flag(for: $0) } ?? ""
        var clean = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let nameFlag = nameCountry.map({ NodeFacets.flag(for: $0) }), !nameFlag.isEmpty, clean.hasPrefix(nameFlag) {
            clean = String(clean.dropFirst(nameFlag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if !flag.isEmpty, clean.hasPrefix(flag) {
            clean = String(clean.dropFirst(flag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (flag, clean.isEmpty ? displayName : clean)
    }

    // MARK: - Darwin Command Observer

    private func registerDarwinObserver() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observerPtr, _, _, _ in
                guard let observerPtr else { return }
                let bridge = Unmanaged<WidgetBridge>.fromOpaque(observerPtr).takeUnretainedValue()
                Task { @MainActor in
                    bridge.consumePendingCommand()
                }
            },
            WidgetShared.commandNotificationName as CFString,
            nil,
            .deliverImmediately
        )
    }

    private func consumePendingCommand() {
        guard let cmd = WidgetShared.consumeCommand() else { return }
        execute(cmd)
    }

    // An explicit choice from an older widget snapshot must still exist.
    // Only a command with no ID may use the displayed server.
    static func commandTarget(requestedID: String?, displayedID: UUID?,
                              resolve: (UUID) -> ProxyConfig?) -> ProxyConfig? {
        if let requestedID { return UUID(uuidString: requestedID).flatMap(resolve) }
        return displayedID.flatMap(resolve)
    }

    private func execute(_ cmd: WidgetCommand) {
        guard let store, let connection else { return }
        // A legacy toggle has no pinned selection. Connect always requires
        // an explicit target, including commands from the Darwin channel.
        if cmd.action == .connect {
            guard let id = cmd.serverID, UUID(uuidString: id) != nil else { return }
        }
        let waiting = connection.waitingForAutoConnect
        let targetID = cmd.action == .toggle ? displayedID(in: store, connection: connection) : nil
        // Do not tear down transport just to stop a pending launch. An
        // explicit switch supersedes the pending launch even if its ID is stale.
        if waiting { connection.cancelAutoConnect(attempt: connection.connectionAttempt) }
        let stop = cmd.action == .disconnect || (cmd.action == .toggle && (connection.modeLocked || waiting))
        if stop {
            if connection.modeLocked { connection.disconnect() }
        } else if let server = Self.commandTarget(requestedID: cmd.serverID, displayedID: targetID,
                                                  resolve: { store.server(withID: $0) }) {
            connection.connectAndRemember(to: server)
        }
        // Replace a stale snapshot even when its requested server no longer exists.
        lastPublished = nil
        publishNow()
    }
}
#endif
