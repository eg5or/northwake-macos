import AppKit

/// Builds the current controls when the user opens the status menu.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private weak var store: ServerStore?
    private weak var connection: ConnectionManager?
    private var loc: Loc?
    private var openWindow: (() -> Void)?

    func configure(store: ServerStore, connection: ConnectionManager, loc: Loc,
                   openWindow: @escaping () -> Void) {
        self.store = store
        self.connection = connection
        self.loc = loc
        self.openWindow = openWindow

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        setVisible(store.settings.showMenuBarIcon)
        setConnected(connection.isConnected)
    }

    func setVisible(_ visible: Bool) {
        statusItem?.isVisible = visible
    }

    func setConnected(_ connected: Bool, degraded: Bool = false) {
        let symbol: String
        if degraded {
            symbol = "exclamationmark.shield"
        } else if connected {
            symbol = "shield.lefthalf.filled"
        } else {
            symbol = "shield.slash"
        }
        statusItem?.button?.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: degraded ? "Northwake (Warning)" : "Northwake"
        )
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let store, let connection, let loc else { return }
        populate(menu, store: store, connection: connection, loc: loc)
    }

    func populate(_ menu: NSMenu,
                  store: ServerStore,
                  connection: ConnectionManager,
                  loc: Loc) {
        menu.removeAllItems()

        if let restoreError = connection.proxyRestoreError {
            menu.addItem(MenuBarActionItem(loc("Restore settings")) {
                connection.retryRestoreProxySettings()
            })
            let warn = NSMenuItem(title: loc("System proxy settings need attention"),
                                  action: nil, keyEquivalent: "")
            warn.toolTip = restoreError
            menu.addItem(warn)
            menu.addItem(.separator())
        }

        if connection.isConnected || connection.state == .connecting {
            menu.addItem(MenuBarActionItem(loc("Disconnect")) { connection.disconnect() })
            let status: String
            if connection.degradedReason != nil {
                status = loc("Proxy unavailable · Traffic may bypass Northwake")
            } else if connection.isConnected {
                status = connection.activeServerName
            } else {
                status = loc("Connecting…")
            }
            menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
            if let name = connection.pendingServerName {
                let title = connection.isConnected ? loc.northwake("Switching to ", "Переключение на ") + name : name
                menu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
        } else if connection.waitingForAutoConnect {
            let attempt = connection.connectionAttempt
            menu.addItem(MenuBarActionItem(loc.northwake("Cancel auto-connect", "Отменить автоподключение")) {
                connection.cancelAutoConnect(attempt: attempt)
            })
            if let target = store.server(withID: NorthwakeStartup.capture(store, connection).targetID) {
                menu.addItem(NSMenuItem(title: target.name, action: nil, keyEquivalent: ""))
            }
        } else if let selected = store.server(withID: store.selectedServerID) {
            let id = selected.id
            let attempt = connection.connectionAttempt
            menu.addItem(MenuBarActionItem(loc("Connect")) {
                guard connection.connectionAttempt == attempt, store.selectedServerID == id,
                      let current = store.server(withID: id) else { return }
                connection.connectAndRemember(to: current)
            })
            menu.addItem(NSMenuItem(title: selected.name, action: nil, keyEquivalent: ""))
        } else {
            menu.addItem(NSMenuItem(title: loc("Select a server"), action: nil, keyEquivalent: ""))
        }
        if connection.isConnected, let issue = connection.configurationIssue,
           !issue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let warning = NSMenuItem(title: loc.northwake("Changes not applied", "Изменения не применены"),
                                     action: nil, keyEquivalent: "")
            warning.toolTip = issue
            menu.addItem(warning)
        }
        menu.addItem(.separator())

        if UserDefaults.standard.bool(forKey: "northwake.verifyAfterWake"), connection.canCheckTunnel {
            menu.addItem(MenuBarActionItem(loc.northwake("Check internet access", "Проверить доступ в интернет")) {
                connection.checkTunnelNow()
            })
            menu.addItem(.separator())
        }

        // Refresh can remove an entry while its menu is open. Retain only
        // the intended ID and resolve the current configuration when clicked.
        let choose: (UUID) -> Void = { [weak store, weak connection] id in
            guard let store, let connection else { return }
            connection.cancelAutoConnect(attempt: connection.connectionAttempt)
            guard let current = store.server(withID: id) else { return }
            connection.connectAndRemember(to: current)
        }

        let ownGroups = store.settings.serverGroups.compactMap { store.representative(for: $0) }
        if !ownGroups.isEmpty {
            let title = loc("Groups")
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = ServerSubmenu(
                title: title,
                servers: { [weak store] in
                    guard let store else { return [] }
                    return store.settings.serverGroups.compactMap { store.representative(for: $0) }
                },
                connection: connection,
                choose: choose)
            menu.addItem(item)
        }

        let subscriptions = store.orderedSubscriptions.filter { sub in
            !sub.servers.isEmpty || sub.declaredGroups.contains { store.representative(for: $0) != nil }
        }
        for subscription in subscriptions {
            let item = NSMenuItem(title: subscription.name, action: nil, keyEquivalent: "")
            item.submenu = ServerSubmenu(
                title: subscription.name,
                groups: { [weak store] in
                    guard let store,
                          let sub = store.subscriptions.first(where: { $0.id == subscription.id })
                    else { return [] }
                    return sub.declaredGroups.compactMap { store.representative(for: $0) }
                },
                servers: { [weak store] in
                    store?.subscriptions
                        .first { $0.id == subscription.id }?.servers ?? []
                },
                connection: connection,
                choose: choose)
            menu.addItem(item)
        }

        if !ownGroups.isEmpty || !subscriptions.isEmpty {
            menu.addItem(.separator())
        }
        menu.addItem(MenuBarActionItem(loc("Open Window")) { [weak self, weak store] in
            if let store {
                DockIcon.setHidden(store.settings.hideDockIcon)
            }
            self?.openWindow?()
            DispatchQueue.main.async { DockIcon.activate() }
        })
        menu.addItem(MenuBarActionItem(loc("Quit Northwake"), keyEquivalent: "q") {
            connection.disconnect()
            NSApp.terminate(nil)
        })
    }
}

/// An item that runs a closure. File-scoped rather than nested so the lazily
/// built server submenu can create the same kind of item.
@MainActor
private final class MenuBarActionItem: NSMenuItem {
    private let perform: () -> Void

    init(_ title: String, keyEquivalent: String = "", perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(invoke), keyEquivalent: keyEquivalent)
        target = self
    }

    required init(coder: NSCoder) {
        fatalError("MenuBarActionItem is created in code")
    }

    @objc private func invoke() {
        perform()
    }
}

/// A source's submenu, filled when it is first opened rather than when the
/// status menu is built. A provider can sell thousands of nodes; building an
/// `NSMenuItem` for every one of them made opening the status menu allocate
/// the whole list on the main thread.
///
/// The item states are refreshed on each open, so the check mark follows the
/// active server or group without rebuilding the menu.
@MainActor
private final class ServerSubmenu: NSMenu, NSMenuDelegate {
    private struct Snapshot: Equatable {
        struct Entry: Equatable {
            let id: UUID
            let name: String
        }
        let groups: [Entry]
        let servers: [Entry]
    }

    private let groupsProvider: () -> [ProxyConfig]
    private let serversProvider: () -> [ProxyConfig]
    private weak var connection: ConnectionManager?
    private let choose: (UUID) -> Void
    private var builtSnapshot: Snapshot?
    private var itemsByID: [(UUID, NSMenuItem)] = []

    init(title: String,
         groups: @escaping () -> [ProxyConfig] = { [] },
         servers: @escaping () -> [ProxyConfig],
         connection: ConnectionManager,
         choose: @escaping (UUID) -> Void) {
        self.groupsProvider = groups
        self.serversProvider = servers
        self.connection = connection
        self.choose = choose
        super.init(title: title)
        delegate = self
    }

    required init(coder: NSCoder) {
        fatalError("ServerSubmenu is created in code")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let groups = groupsProvider()
        let servers = serversProvider()
        let snapshot = Snapshot(
            groups: groups.map { Snapshot.Entry(id: $0.id, name: $0.name) },
            servers: servers.map { Snapshot.Entry(id: $0.id, name: $0.name) }
        )
        if snapshot != builtSnapshot {
            removeAllItems()
            itemsByID.removeAll(keepingCapacity: true)
            for group in groups {
                let item = MenuBarActionItem(group.name) { [choose, id = group.id] in choose(id) }
                addItem(item)
                itemsByID.append((group.id, item))
            }
            if !groups.isEmpty && !servers.isEmpty {
                addItem(.separator())
            }
            for server in servers {
                let item = MenuBarActionItem(server.name) { [choose, id = server.id] in choose(id) }
                addItem(item)
                itemsByID.append((server.id, item))
            }
            builtSnapshot = snapshot
        }
        let activeID = connection?.activeServerID
        for (id, item) in itemsByID {
            item.state = activeID == id ? .on : .off
        }
    }
}
