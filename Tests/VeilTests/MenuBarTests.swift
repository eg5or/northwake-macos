import AppKit
import SwiftUI
import XCTest
import os
@testable import Veil

final class MenuBarTests: XCTestCase {

    func testStartupRechecksThePinnedIDWhileWaitingForWiFi() {
        let selection = UUID()
        let pin = UUID()
        let startup = NorthwakeStartup(enabled: true, selection: selection, pin: pin.uuidString,
                                       mode: .tun, attempt: UUID())
        var ids: Set<UUID> = [pin, selection]
        let launch = startup.presentation(startHidden: true, showMenuBarIcon: true,
                                          hasPendingDeepLink: false, serverExists: ids.contains)
        XCTAssertTrue(launch.hidden)

        func step(reachable: Bool, expired: Bool = false) -> NorthwakeStartup.Action {
            startup.action(current: startup, state: .disconnected, available: launch.available,
                           pathObserved: true, reachable: reachable, expired: expired,
                           serverExists: ids.contains)
        }
        XCTAssertEqual(step(reachable: false), .wait)
        ids.remove(pin)
        XCTAssertEqual(step(reachable: false), .missing)
        XCTAssertEqual(step(reachable: true), .missing)
        XCTAssertEqual(step(reachable: false, expired: true), .missing)
        XCTAssertFalse(startup.presentation(startHidden: true, showMenuBarIcon: true,
                                            hasPendingDeepLink: false, serverExists: ids.contains).hidden)
    }

    func testExplicitOpenWinsOverDeferredHideEvenAfterLinkIsConsumed() {
        for enabled in [false, true] {
            let startup = NorthwakeStartup(enabled: enabled, selection: UUID(), pin: nil,
                                           mode: .tun, attempt: UUID())
            let result = startup.presentation(startHidden: true, showMenuBarIcon: true,
                                              hasPendingDeepLink: false, windowRequested: true,
                                              serverExists: { _ in true })
            XCTAssertTrue(result.available)
            XCTAssertFalse(result.hidden)
        }
    }

    @MainActor
    func testCrashCleanupIsSubmittedBeforeImmediateWidgetOrSocketStarts() {
        for enabled in [true, false] {
            let connection = ConnectionManager(monitorNetwork: false)
            let startup = NorthwakeStartup(enabled: enabled, selection: UUID(), pin: nil,
                                           mode: .tun, attempt: connection.connectionAttempt)
            let steps = OSAllocatedUnfairLock(initialState: [String]())
            startup.beginPrimary(connection: connection, cleanup: {
                steps.withLock { $0.append("cleanup") }
                return []
            }) { _ in } enableCommands: {
                XCTAssertEqual(connection.waitingForAutoConnect, enabled)
                connection.cancelAutoConnect(attempt: startup.attempt)
                for command in ["widget", "socket"] {
                    ConnectionManager.enqueueTransport({
                        steps.withLock { $0.append(command) }
                    }, completion: { _ in })
                }
            }
            // Only marker closures run on the transport queue. No helper, IPC or VPN.
            ConnectionManager.waitForTransport()
            XCTAssertEqual(steps.withLock { $0 }, ["cleanup", "widget", "socket"])
            XCTAssertFalse(connection.waitingForAutoConnect)
        }
    }

    @MainActor
    func testPendingLaunchCanBeStoppedWithoutTouchingTheTransport() {
        let connection = ConnectionManager(monitorNetwork: false)
        let first = connection.connectionAttempt
        connection.pendingStartupAttempt = first
        XCTAssertTrue(connection.waitingForAutoConnect)
        connection.cancelAutoConnect(attempt: first)
        XCTAssertFalse(connection.waitingForAutoConnect)
        XCTAssertNil(connection.pendingStartupAttempt)
        XCTAssertEqual(connection.connectionAttempt, first)
        XCTAssertEqual(connection.state, .disconnected)

        // A stale menu item cannot cancel another attempt. A later manual
        // connection invalidates the wait even if already disconnected again.
        let second = UUID()
        connection.connectionAttempt = second
        connection.pendingStartupAttempt = second
        connection.cancelAutoConnect(attempt: first)
        XCTAssertTrue(connection.waitingForAutoConnect)
        connection.connectionAttempt = UUID()
        XCTAssertFalse(connection.waitingForAutoConnect)
    }

    @MainActor
    func testWidgetNeverSubstitutesAnAvailableNodeForAnExplicitChoice() {
        let node = ProxyConfig(name: "Current", proto: .vless, address: "node.invalid", port: 443)
        func target(_ requested: String?, _ displayed: UUID?) -> UUID? {
            WidgetBridge.commandTarget(requestedID: requested, displayedID: displayed) {
                $0 == node.id ? node : nil
            }?.id
        }
        XCTAssertNil(target("invalid", node.id))
        XCTAssertNil(target(UUID().uuidString, node.id))
        XCTAssertNil(target(nil, UUID()))
        XCTAssertNil(target(nil, nil))
        XCTAssertEqual(target(nil, node.id), node.id)
        XCTAssertEqual(target(node.id.uuidString, UUID()), node.id)
    }

    @MainActor
    private func makeStore() -> (ServerStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ServerStore(fileURL: directory.appendingPathComponent("store.json"))
        return (store, directory)
    }

    @MainActor
    func testMenuBarShowsUserGroupsAndSubscriptionDeclaredGroups() throws {
        let previousVault = Keychain.swapVaultForTesting(Keychain.inMemoryVaultForTesting())
        let (store, directory) = makeStore()
        defer {
            store.flushPendingSave()
            _ = Keychain.swapVaultForTesting(previousVault)
            try? FileManager.default.removeItem(at: directory)
        }

        let nl = ProxyConfig(name: "NL 1", proto: .vless, address: "nl.example", port: 443)
        let de = ProxyConfig(name: "DE 1", proto: .vless, address: "de.example", port: 443)
        let declaredGroup = ServerGroup(name: "Auto Fastest", kind: .urltest, memberIDs: [nl.id, de.id])
        store.addOrUpdateSubscription(
            name: "Provider A",
            url: "https://provider-a.example/sub",
            servers: [nl, de],
            groups: [declaredGroup],
            metadata: SubscriptionMetadata(),
            format: .links
        )
        let ownGroup = ServerGroup(name: "My EU Group", kind: .selector, memberIDs: [nl.id, de.id])
        let emptyGroup = ServerGroup(name: "Empty Group", kind: .selector, memberIDs: [])
        store.settings.serverGroups = [ownGroup, emptyGroup]

        let controller = MenuBarController()
        let connection = ConnectionManager()
        let loc = Loc(language: .en)
        let menu = NSMenu()
        controller.populate(menu, store: store, connection: connection, loc: loc)

        let submenuItems = menu.items.filter { $0.submenu != nil }
        XCTAssertEqual(submenuItems.map(\.title), ["Groups", "Provider A"])

        // Trigger lazy population of the Groups submenu.
        let groupsSubmenu = try XCTUnwrap(submenuItems[0].submenu)
        groupsSubmenu.delegate?.menuNeedsUpdate?(groupsSubmenu)
        XCTAssertEqual(groupsSubmenu.items.map(\.title), ["My EU Group"])

        // Trigger lazy population of the subscription submenu: declared group, separator, then servers.
        let providerSubmenu = try XCTUnwrap(submenuItems[1].submenu)
        providerSubmenu.delegate?.menuNeedsUpdate?(providerSubmenu)
        XCTAssertEqual(providerSubmenu.items.count, 4)
        XCTAssertEqual(providerSubmenu.items[0].title, "Auto Fastest")
        XCTAssertTrue(providerSubmenu.items[1].isSeparatorItem)
        XCTAssertEqual(providerSubmenu.items[2].title, "NL 1")
        XCTAssertEqual(providerSubmenu.items[3].title, "DE 1")

        // Renaming a group refreshes its menu title on next open.
        store.settings.serverGroups[0].name = "Renamed EU Group"
        groupsSubmenu.delegate?.menuNeedsUpdate?(groupsSubmenu)
        XCTAssertEqual(groupsSubmenu.items.map(\.title), ["Renamed EU Group"])
    }

    @MainActor
    func testMenuBarOmitsGroupsSubmenuWhenNoResolvableGroupsExistAndRespectsPinOrder() throws {
        let previousVault = Keychain.swapVaultForTesting(Keychain.inMemoryVaultForTesting())
        let (store, directory) = makeStore()
        defer {
            store.flushPendingSave()
            _ = Keychain.swapVaultForTesting(previousVault)
            try? FileManager.default.removeItem(at: directory)
        }

        let us1 = ProxyConfig(name: "US 1", proto: .vless, address: "us1.example", port: 443)
        let us2 = ProxyConfig(name: "US 2", proto: .vless, address: "us2.example", port: 443)
        store.addOrUpdateSubscription(
            name: "B Sub",
            url: "https://b.example/sub",
            servers: [us1],
            metadata: SubscriptionMetadata(),
            format: .links
        )
        let pinnedID = try XCTUnwrap(store.addOrUpdateSubscription(
            name: "A Pinned",
            url: "https://a.example/sub",
            servers: [us2],
            metadata: SubscriptionMetadata(),
            format: .links
        ))
        store.togglePinned(subscriptionID: pinnedID)
        store.settings.serverGroups = [
            ServerGroup(name: "Orphan", kind: .selector, memberIDs: [UUID()])
        ]

        let controller = MenuBarController()
        let connection = ConnectionManager()
        let loc = Loc(language: .en)
        let menu = NSMenu()
        controller.populate(menu, store: store, connection: connection, loc: loc)

        let submenuItems = menu.items.filter { $0.submenu != nil }
        XCTAssertEqual(submenuItems.map(\.title), ["A Pinned", "B Sub"])
    }

    @MainActor
    func testHorizontalWheelScrollFindsEnclosingSwiftUIScrollViewAndScrolls() throws {
        let view = ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(0..<30, id: \.self) { index in
                    Button("Country \(index)") {}
                        .buttonStyle(.plain)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .background(HorizontalWheelScroll())
        }
        .mask {
            HStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 12)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 24)
            }
        }
        .frame(width: 240, height: 32)

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 240, height: 32)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 32),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        func findMonitor(in root: NSView) -> HorizontalWheelScroll.MonitorView? {
            if let found = root as? HorizontalWheelScroll.MonitorView { return found }
            for child in root.subviews {
                if let found = findMonitor(in: child) { return found }
            }
            return nil
        }

        let monitor = try XCTUnwrap(findMonitor(in: hosting))
        let scrollView = try XCTUnwrap(monitor.enclosingScrollView)
        let documentView = try XCTUnwrap(scrollView.documentView)
        XCTAssertGreaterThan(documentView.frame.width, scrollView.contentView.bounds.width)

        // Verify .mask does not break hitTest against the enclosing scroll view.
        if let hit = window.contentView?.hitTest(NSPoint(x: 120, y: 16)) {
            XCTAssertTrue(hit === scrollView || hit.isDescendant(of: scrollView))
        }

        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 0, accuracy: 0.5)
        monitor.scrollHorizontally(in: scrollView, deltaY: -20, precise: false)
        let afterRight = scrollView.contentView.bounds.origin.x
        XCTAssertGreaterThan(afterRight, 0)

        monitor.scrollHorizontally(in: scrollView, deltaY: 20, precise: false)
        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 0, accuracy: 0.5)
    }
}
