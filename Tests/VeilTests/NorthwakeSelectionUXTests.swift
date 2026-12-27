import XCTest
@testable import Veil

final class NorthwakeSelectionUXTests: XCTestCase {
    @MainActor
    func testListNavigationNeverChangesTheStartupTargetOrPersistsOnAnUnrelatedSave() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("store.json")
        let store = ServerStore(fileURL: url)
        defer {
            store.flushPendingSave()
            try? FileManager.default.removeItem(at: directory)
        }
        let a = ProxyConfig(name: "Same", proto: .trojan, address: "a.invalid", port: 443)
        let b = ProxyConfig(name: "Same", proto: .trojan, address: "b.invalid", port: 443)
        store.addManualServers([a, b])
        store.select(a.id)
        store.highlight(b.id)
        store.settings.showHiddenNodes.toggle()
        store.save()
        store.flushPendingSave()

        XCTAssertEqual(store.highlightedServerID, b.id)
        XCTAssertEqual(store.selectedServerID, a.id)
        XCTAssertEqual(store.settings.lastSelectedServerID, a.id)
        XCTAssertEqual(ServerStore(fileURL: url).highlightedServerID, a.id)
        XCTAssertEqual(NorthwakeStartup.target(enabled: true, selection: store.selectedServerID, pin: nil), a.id)
        XCTAssertEqual(NorthwakeStartup.target(enabled: true, selection: store.selectedServerID,
                                             pin: b.id.uuidString), b.id)

        // Confirming the same selection also clears the temporary cursor.
        store.select(a.id)
        XCTAssertEqual(store.highlightedServerID, a.id)
        store.select(b.id)
        store.flushPendingSave()
        XCTAssertEqual(ServerStore(fileURL: url).selectedServerID, b.id)
    }

    @MainActor
    func testSelectionConfirmationCannotReviveARemovedNodeOrEmptyGroup() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ServerStore(fileURL: directory.appendingPathComponent("store.json"))
        defer {
            store.flushPendingSave()
            try? FileManager.default.removeItem(at: directory)
        }
        let a = ProxyConfig(name: "Same", proto: .trojan, address: "a.invalid", port: 443)
        let b = ProxyConfig(name: "Same", proto: .trojan, address: "b.invalid", port: 443)
        let group = ServerGroup(name: "Group", kind: .selector, memberIDs: [b.id])
        store.addManualServers([a, b], groups: [group])
        store.select(a.id)
        store.highlight(group.id)
        XCTAssertNotNil(store.server(withID: group.id))
        store.removeServer(id: b.id)
        XCTAssertEqual(store.highlightedServerID, a.id)
        for stale in [b.id, group.id] {
            store.select(stale)
            XCTAssertEqual(store.selectedServerID, a.id)
            XCTAssertEqual(store.settings.lastSelectedServerID, a.id)
        }
    }

    @MainActor
    func testReturnRechecksFocusAndVisibilityAndResolvesTheUnmodifiedProfile() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ServerStore(fileURL: directory.appendingPathComponent("store.json"))
        defer {
            store.flushPendingSave()
            try? FileManager.default.removeItem(at: directory)
        }
        let a = ProxyConfig(name: "Same", proto: .trojan, address: "a.invalid", port: 443)
        let b = ProxyConfig(name: "Same", proto: .trojan, address: "b.invalid", port: 443)
        store.addManualServers([a, b])
        store.select(a.id)
        store.rename(serverID: b.id, to: "Custom")
        store.highlight(b.id)
        let rows = store.listSections(filter: ListFilter())
        XCTAssertEqual(ServerListView.selectedRow(in: rows, id: b.id)?.name, "Custom")
        XCTAssertEqual(ServerListView.connectionTarget(b.id, in: rows, store: store), b)
        XCTAssertNil(ServerListView.connectionTarget(a.id, in: rows, store: store))
        XCTAssertNil(ServerListView.connectionTarget(b.id, in: [], store: store))
        store.removeServer(id: b.id)
        XCTAssertNil(ServerListView.connectionTarget(b.id, in: rows, store: store))
        XCTAssertEqual(store.highlightedServerID, a.id)
    }

    @MainActor
    func testReturnCanReverseAnInFlightSwitchButDoesNotRepeatItsDestination() {
        let a = UUID(), b = UUID()
        XCTAssertFalse(ServerListView.canActivate(a, state: .connected, active: a, pending: nil))
        XCTAssertTrue(ServerListView.canActivate(a, state: .connected, active: a, pending: b))
        XCTAssertFalse(ServerListView.canActivate(b, state: .connected, active: a, pending: b))
        XCTAssertTrue(ServerListView.canActivate(b, state: .connected, active: a, pending: nil))
        XCTAssertFalse(ServerListView.canActivate(a, state: .connecting, active: nil, pending: b))
        XCTAssertTrue(ServerListView.canActivate(a, state: .failed("fixture"), active: nil, pending: nil))
    }

    @MainActor
    func testWidgetShowsConfirmedRouteDuringASelectorSwitchAndPendingTargetOnlyForAFullStart() {
        let a = UUID(), b = UUID()
        XCTAssertEqual(WidgetBridge.displayedID(state: .connected, active: a, pending: b, selected: a), a)
        XCTAssertEqual(WidgetBridge.displayedID(state: .connected, active: b, pending: nil, selected: a), b)
        XCTAssertEqual(WidgetBridge.displayedID(state: .connecting, active: nil, pending: b, selected: a), b)
        XCTAssertNil(WidgetBridge.displayedID(state: .connecting, active: nil, pending: nil, selected: a))
        XCTAssertEqual(WidgetBridge.displayedID(state: .failed("fixture"), active: nil, pending: nil, selected: a), a)
    }
}
