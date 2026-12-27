import XCTest
@testable import Veil
import VeilWidgetShared

final class WidgetSharedTests: XCTestCase {
    func testSnapshotRoundTripsJSON() throws {
        let now = Date(timeIntervalSince1970: 1_797_430_000)
        let snap = WidgetSnapshot(
            isConnected: true,
            isConnecting: false,
            modeLabel: "TUN",
            activeServerID: "11111111-1111-1111-1111-111111111111",
            activeServerName: "Frankfurt Reality",
            activeServerFlag: "🇩🇪",
            activePingMs: 32,
            connectedSince: now.addingTimeInterval(-120),
            totalServers: 4,
            servers: [
                .init(id: "11111111-1111-1111-1111-111111111111",
                      name: "Frankfurt Reality",
                      flag: "🇩🇪",
                      protocolLabel: "VLESS",
                      pingMs: 32,
                      isSelected: true)
            ],
            updatedAt: now
        )

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(snap)

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = try dec.decode(WidgetSnapshot.self, from: data)
        XCTAssertEqual(decoded, snap)
    }

    func testCommandRoundTripsJSON() throws {
        let now = Date(timeIntervalSince1970: 1_797_430_000)
        let cmd = WidgetCommand(action: .connect, serverID: "abc-123", issuedAt: now)

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(cmd)

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = try dec.decode(WidgetCommand.self, from: data)
        XCTAssertEqual(decoded, cmd)
    }

    func testPowerLinksKeepTheirActionAndDisplayedServerWhileConfirmationIsOpen() throws {
        var snapshot = WidgetSnapshot.empty
        let shownID = "11111111-1111-1111-1111-111111111111"
        snapshot.activeServerID = shownID
        let connect = try XCTUnwrap(snapshot.powerURL)
        snapshot.isConnecting = true
        snapshot.activeServerID = "22222222-2222-2222-2222-222222222222"
        let stop = try XCTUnwrap(snapshot.powerURL)
        XCTAssertEqual(connect.absoluteString, "northwake://connect/" + shownID)
        XCTAssertEqual(VeilDeepLink.parse(connect), .widget(connect))
        XCTAssertEqual(WidgetCommand(url: connect)?.action, .connect)
        XCTAssertEqual(WidgetCommand(url: connect)?.serverID, shownID)

        snapshot.isConnecting = false
        XCTAssertEqual(stop.absoluteString, "northwake://disconnect")
        XCTAssertEqual(WidgetCommand(url: stop)?.action, .disconnect)
        snapshot.isConnected = true
        snapshot.activeServerID = nil
        XCTAssertEqual(snapshot.powerURL, stop)
    }

    func testConnectNeedsAValidDisplayedIDAndNeverFallsBackToToggle() throws {
        var snapshot = WidgetSnapshot.empty
        snapshot.servers = [.init(id: "11111111-1111-1111-1111-111111111111", name: "Other",
                                  flag: "", protocolLabel: "HTTP", pingMs: nil, isSelected: false)]
        XCTAssertNil(snapshot.powerURL)
        snapshot.activeServerID = "bad-id"
        XCTAssertNil(snapshot.powerURL)
        for suffix in ["", "/", "/invalid", "/11111111-1111-1111-1111-111111111111/extra"] {
            let url = try XCTUnwrap(URL(string: "northwake://connect" + suffix))
            XCTAssertNil(VeilDeepLink.parse(url))
            XCTAssertNil(WidgetCommand(url: url))
        }
        let legacy = try XCTUnwrap(URL(string: "northwake://toggle"))
        XCTAssertEqual(WidgetCommand(url: legacy)?.action, .toggle)
    }

    func testDeepLinkRoutesSubscriptionsAndWidgetActionsWithoutConflict() throws {
        let subTarget = "https://panel.example.com/sub/token?sig=a%2Bb"
        let addURL = try XCTUnwrap(URL(string: "northwake://add/" + subTarget))
        XCTAssertEqual(VeilDeepLink.parse(addURL), .addSubscription(subTarget))

        let toggleURL = try XCTUnwrap(URL(string: "northwake://toggle"))
        XCTAssertEqual(VeilDeepLink.parse(toggleURL), .widget(toggleURL))

        let disconnectURL = try XCTUnwrap(URL(string: "northwake://disconnect"))
        XCTAssertEqual(VeilDeepLink.parse(disconnectURL), .widget(disconnectURL))

        let connectURL = try XCTUnwrap(URL(string: "northwake://connect/11111111-1111-1111-1111-111111111111"))
        XCTAssertEqual(VeilDeepLink.parse(connectURL), .widget(connectURL))

        let unknownURL = try XCTUnwrap(URL(string: "northwake://unknown/path"))
        XCTAssertNil(VeilDeepLink.parse(unknownURL))

        let otherScheme = try XCTUnwrap(URL(string: "https://example.com/toggle"))
        XCTAssertNil(VeilDeepLink.parse(otherScheme))
    }
}
