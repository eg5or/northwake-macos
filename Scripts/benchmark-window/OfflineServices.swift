import Foundation
import VeilHelperKit

// This guard is injected into the generated manager and pinger sources.
// Stop before any accidental connection or probe can start.
enum OfflineIsolation {
    static func reject() { _exit(71) }
}

// Replacements for Core/Keychain.swift and Core/PrivilegedHelper.swift.
// No credential is retained. The synthetic store reads no existing file.
enum Keychain {
    static let isAvailable = true
    static func get(account: String) -> String? { nil }
    @discardableResult static func set(_ value: String, account: String) -> Bool { true }
    @discardableResult static func remove(account: String) -> Bool { true }
}

enum KeychainAccount {
    static func subscriptionURL(_ id: UUID) -> String { "fixture-url" }
    static func subscriptionHWID(_ id: UUID) -> String { "fixture-id" }
    static let legacyAPIToken = "fixture-token"
}

enum PrivilegedHelper {
    static let isInstalled = false
    static let isReady = false
    static let installedVersion: Int? = nil
    static let bundledPayloadDirectory: URL? = nil

    static func coreLogSnapshot() -> CoreLogSnapshot? { nil }
    static func coreStatus() -> (running: Bool, log: String?) { (false, nil) }

    // Treat any unexpected transport operation as a failed benchmark.
    static func startCore(config: Data) throws { _exit(71) }
    static func reloadCore(config: Data) throws { _exit(71) }
    static func stopCore() throws { _exit(71) }
}
