import AppIntents
import Foundation
import VeilWidgetShared

// Only WidgetBridge can publish a snapshot. Writing one here after dispatch
// could overwrite a later success, failure or disconnect from the app.

struct ToggleVeilConnectionIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Northwake VPN"
    static let description = IntentDescription("Connect or disconnect Northwake VPN.")

    init() {}

    func perform() async throws -> some IntentResult {
        WidgetShared.writeCommand(WidgetCommand(action: .toggle))
        return .result()
    }
}

struct SwitchVeilServerIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch Northwake Server"
    static let description = IntentDescription("Connect Northwake VPN to a specific server.")

    @Parameter(title: "Server ID")
    var serverID: String

    init() {
        self.serverID = ""
    }

    init(serverID: String) {
        self.serverID = serverID
    }

    func perform() async throws -> some IntentResult {
        guard UUID(uuidString: serverID) != nil else { return .result() }
        WidgetShared.writeCommand(WidgetCommand(action: .connect, serverID: serverID))
        return .result()
    }
}
