import AppKit
import SwiftUI
import Darwin

// This file is compiled together with the original manager and pinger sources
// in a single Swift file, granting fileprivate access only to the fixture.
extension ConnectionManager {
    func presentOffline(_ node: ProxyConfig) {
        mode = .tun
        activeMode = .tun
        activeServer = node
        activeServerID = node.id
        activeServerName = node.name
        autoReconnect = false
        notifyOnConnect = false
        connectedSince = Date(timeIntervalSinceNow: -710)
        state = .connected
        wakeProbe = WakeProbe(request: { _ in _exit(71) })
    }

    var offlineTransport: Bool {
        tunActive && !transportStarted && !localCore.isRunning && networkMonitor == nil
            && controlClient == nil && !isReconnecting
    }
}

extension PingTester {
    func presentOffline(_ nodes: [ProxyConfig]) {
        for (i, node) in nodes.enumerated() {
            results[node.id] = 15 + i * 31 % 107
        }
    }
}

@MainActor
enum FixtureClock {
    static var tickCount = 0
    static var loops = 0

    static func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { exit(70) }
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) +
          Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) * 0.000001
    }
}

extension TrafficMonitor {
    func runOffline() async {
        FixtureClock.loops += 1
        let clock = ContinuousClock()
        let tZero = clock.now
        var sent: UInt64 = 123456789
        var received: UInt64 = 345678912
        while !Task.isCancelled {
            let n = UInt64(FixtureClock.tickCount)
            let up: UInt64 = 21000 + (n * 31313 % 235005)
            let down: UInt64 = 62000 + (n * 191173 % 4499119)
            sent += up
            received += down
            apply(.init(up: up, down: down, upTotal: sent, downTotal: received,
                        vpnUp: sent, vpnDown: received, tcpActive: 6 + n % 17, udpActive: 2))
            FixtureClock.tickCount += 1
            do {
                try await clock.sleep(until: tZero + .seconds(FixtureClock.tickCount),
                                      tolerance: .milliseconds(2))
            } catch {
                return
            }
        }
    }
}

@main
@MainActor
enum WindowFixture {
    static func main() {
        let env = ProcessInfo.processInfo.environment
        guard let id = env["BENCH_ID"], id.hasPrefix("local.northwake.WindowBenchmark."),
              Bundle.main.bundleIdentifier == id, let workspace = env["BENCH_ROOT"],
              !workspace.isEmpty, let root = env["NORTHWAKE_DATA_DIR"],
              root == workspace + "/data", env["HOME"] == workspace + "/home",
              env["CFFIXED_USER_HOME"] == env["HOME"],
              Bundle.main.bundleURL.deletingLastPathComponent().path == workspace
        else {
            print("Use run.py to start the isolated window benchmark.")
            exit(64)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 32) { _exit(124) }
        UserDefaults.standard.register(defaults: [
            "update.automatic": false,
            "northwake.probeOnOpen": false,
            "northwake.quiet": false,
        ])
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let url = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent("empty-" + UUID().uuidString + ".json")
        let store = ServerStore(fileURL: url, writeData: { _, _ in true })
        store.settings.mode = .tun
        store.settings.language = .ru
        let families = ["Zone A", "Zone B", "Zone C", "Zone D", "Zone E", "Zone F", "Zone G"]
        for group in 0..<2 {
            var nodes: [ProxyConfig] = []
            for j in 0..<98 {
                let name = families[j / 14] + " " + String(1 + j % 14)
                var node = ProxyConfig(name: name, proto: .vless, address: "fixture-\(group)-\(j).invalid", port: 443)
                node.id = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", group * 98 + j + 1))!
                nodes.append(node)
            }
            _ = store.addOrUpdateSubscription(name: "Offline group \(group + 1)",
                url: "https://fixture-\(group).invalid/demo", servers: nodes, metadata: .init(), format: .links)
        }
        let nodes = store.allServers
        let expected = nodes.map(\.id)
        guard nodes.count == 196, store.subscriptions.count == 2, Set(expected).count == 196 else { exit(65) }
        store.select(nodes[1].id)
        store.flushPendingSave()
        let core = ConnectionManager.NativeCore(start: { _, _ in _exit(71) }, stop: {}, snapshot: { _ in nil })
        let connection = ConnectionManager(nativeCore: core, monitorNetwork: false)
        connection.bind(store)
        connection.presentOffline(nodes[1])
        let loc = Loc(language: .ru)
        connection.loc = loc
        let pinger = PingTester()
        pinger.presentOffline(nodes)
        let control = ControlServer()
        control.ownsSocket = false
        guard connection.offlineTransport, !control.isRunning else { exit(71) }
        let ui = ContentView()
            .hideWindowTitle()
            .veilEnvironment(store: store, connection: connection, pinger: pinger,
                             loc: loc, control: control, updater: UpdateChecker())
            .environment(DeepLinkCoordinator())
            .allowsHitTesting(false)
            .frame(width: 940, height: 700)
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 940, height: 700),
                             styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isFloatingPanel = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.title = "Northwake • Offline window benchmark"
        window.contentView = NSHostingView(rootView: ui)
        window.center()
        window.orderFrontRegardless()
        Task { @MainActor in
            // The first tick is immediate. Start midway between ticks four and five.
            while FixtureClock.tickCount < 4 {
                try? await Task.sleep(for: .milliseconds(16))
            }
            try? await Task.sleep(for: .milliseconds(490))
            let clock = ContinuousClock()
            let started = clock.now
            let cpu0 = FixtureClock.cpuSeconds()
            let t0 = FixtureClock.tickCount
            let loops = FixtureClock.loops
            var shown = 0
            var samples: [Double] = []
            var previousInstant = started
            var prior = cpu0
            for i in 1...15 {
                try? await clock.sleep(until: started + .seconds(i), tolerance: .milliseconds(2))
                let cpu = FixtureClock.cpuSeconds()
                let instant = clock.now
                let interval = previousInstant.duration(to: instant).components
                let elapsed = Double(interval.seconds) + Double(interval.attoseconds) * 1.0e-18
                samples.append(100 * (cpu - prior) / elapsed)
                previousInstant = instant
                prior = cpu
                if window.occlusionState.contains(.visible) && window.isVisible { shown += 1 }
            }
            let duration = started.duration(to: previousInstant).components
            let wall = Double(duration.seconds) + Double(duration.attoseconds) * 1.0e-18
            let used = prior - cpu0
            let ticks = FixtureClock.tickCount - t0
            let valid = shown == 15 && ticks == 15 && t0 == 4 && loops == 1 && FixtureClock.loops == loops
                && expected == store.allServers.map(\.id) && connection.offlineTransport
                && connection.activeServerID == nodes[1].id && !control.isRunning
                && !pinger.isBusy && !pinger.isDetectingCountries
                && (14.95...15.25).contains(wall)
            print("groups=2 nodes=196 connected=synthetic visible=\(shown)/15 " +
                  "rates=\(ticks) samplerLoops=\(FixtureClock.loops) valid=\(valid)")
            print(String(format: "wallSeconds=%.4f cpuSeconds=%.5f meanCPU=%.3f%%", wall, used, 100 * used / wall))
            print("perSecond=" + samples.map { String(format: "%.2f", $0) }.joined(separator:","))
            window.close()
            exit(valid ? 0 : 66)
        }
        app.run()
    }
}
