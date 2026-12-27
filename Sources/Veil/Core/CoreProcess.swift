// The macOS system proxy runs the bundled core as the current user.
#if os(macOS)
import Foundation

/// Safe replacement for the SPM-synthesized `Bundle.module`.
///
/// `Bundle.module` is a `static let` whose initializer calls `fatalError(…)`
/// when the `Veil_Veil.bundle` resource bundle can't be located —
/// so *merely accessing it* hard-crashes the app (e.g. when the .app is run
/// from a copy/volume where the resource bundle didn't come along). This finder
/// performs the same candidate search but returns `nil` instead of trapping.
enum ResourceBundle {
    private final class BundleFinder {}

    static let module: Bundle? = {
        let bundleName = "Veil_Veil"

        var candidates = [
            Bundle.main.resourceURL,
            Bundle(for: BundleFinder.self).resourceURL,
            Bundle(for: BundleFinder.self).bundleURL.deletingLastPathComponent(),
            Bundle.main.bundleURL,
        ]

        // Bundle next to the running executable (handy for `swift run`).
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
        candidates.append(exeDir)
        candidates.append(exeDir.deletingLastPathComponent())

        for candidate in candidates {
            let url = candidate?.appendingPathComponent(bundleName + ".bundle")
            if let url, let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return nil
    }()
}

/// Locates a bundled (or system) core executable by name.
enum CoreBinary {
    /// Finds an executable named `name` in the application resources.
    static func locate(_ name: String) -> URL? {
        // 1. SPM resource bundle — where `.copy("Resources/…")` lands.
        if let resourceURL = ResourceBundle.module?.url(forResource: name, withExtension: nil) {
            return resourceURL
        }
        // 2. Main bundle (in case resources are flattened into the app bundle).
        if let resourceURL = Bundle.main.url(forResource: name, withExtension: nil) {
            return resourceURL
        }
        // 3. Next to the running binary (handy for `swift run`).
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
        let sibling = exeDir.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        // 4. A few common install locations / PATH fallbacks.
        for dir in ["/usr/local/bin", "/opt/homebrew/bin"] {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    /// Reads the version from the executable being used, including installed
    /// helper payloads and local development binaries.
    static func version(at binary: URL) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = binary
        process.arguments = ["version"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            try process.run()
            guard exited.wait(timeout: .now() + 3) == .success else {
                if process.isRunning { process.terminate() }
                return nil
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard process.terminationStatus == 0,
                  let line = String(data: data, encoding: .utf8)?.split(whereSeparator: \.isNewline).first
            else { return nil }
            let words = line.split(separator: " ")
            let version = words.dropFirst().first
            return version.map(String.init)
        } catch {
            return nil
        }
    }

}

@MainActor
final class CoreProcess {
    /// Only this handle crosses to the transport queue. A superseding switch
    /// can wait for the same child, even if an earlier wait timed out.
    final class ExitWait: Sendable {
        private let completion = DispatchGroup()

        fileprivate init() { completion.enter() }
        fileprivate func signal() { completion.leave() }

        func waitForExit(timeout: TimeInterval = 2) -> Bool {
            completion.wait(timeout: .now() + timeout) == .success
        }
    }

    enum LaunchError: LocalizedError {
        case previousStillRunning

        var errorDescription: String? { "The previous routing core has not stopped yet." }
    }

    private var process: Process?
    private var exitWait: ExitWait?
    private var stopping = false
    /// Remove credentials immediately on a requested stop, even if the child
    /// takes a while to release its listeners.
    private var configURL: URL?

    /// Called on the main queue with each new log line.
    var onLog: (@Sendable (String) -> Void)?
    /// Called on the main queue when the process exits unexpectedly.
    var onExit: (@Sendable (Int32) -> Void)?

    var isRunning: Bool { !stopping && process?.isRunning == true }

    func start(configData: Data, binary: URL) throws {
        if let exitWait, !exitWait.waitForExit(timeout: 0) {
            throw LaunchError.previousStillRunning
        }

        let tmpDir = FileManager.default.temporaryDirectory
        let configURL = tmpDir.appendingPathComponent("veil-config-\(UUID().uuidString).json")
        // Owner-only: it carries the node's UUID or password.
        guard FileManager.default.createFile(atPath: configURL.path, contents: configData,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["run", "-c", configURL.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        let logCallback = onLog
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            // Decoded leniently: a read can end inside a multi-byte character,
            // and the strict initialiser threw the whole chunk away for it.
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { logCallback?(text) }
        }

        let exitCallback = onExit
        let exit = ExitWait()
        proc.terminationHandler = { [weak self] p in
            pipe.fileHandleForReading.readabilityHandler = nil
            try? FileManager.default.removeItem(at: configURL)
            let status = p.terminationStatus
            // Signal off the main queue. A queued cleanup for A must never
            // clear a replacement B or trigger an unsolicited reconnect.
            exit.signal()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.exitWait === exit else { return }
                self.process = nil
                self.configURL = nil
                self.exitWait = nil
                if !self.stopping { exitCallback?(status) }
            }
        }

        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            pipe.fileHandleForReading.readabilityHandler = nil
            exit.signal()
            try? FileManager.default.removeItem(at: configURL)
            throw error
        }
        self.stopping = false
        self.exitWait = exit
        self.process = proc
        self.configURL = configURL
    }

    /// Send TERM once. Keep the process and its completion handle until exit
    /// so a second switch cannot skip the wait for the same SOCKS/HTTP ports.
    @discardableResult
    func beginStop() -> ExitWait? {
        guard !stopping else { return exitWait }
        stopping = true
        if let configURL {
            try? FileManager.default.removeItem(at: configURL)
            self.configURL = nil
        }
        if let process, process.isRunning { process.terminate() }
        return exitWait
    }

    /// Preserve the bounded synchronous stop for the existing shutdown path.
    func stop(wait: Bool = true) {
        let outgoing = beginStop()
        if wait { _ = outgoing?.waitForExit(timeout: 0.5) }
    }
}
#endif
