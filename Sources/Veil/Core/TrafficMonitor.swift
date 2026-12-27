#if os(macOS)
import Foundation
import Observation

/// Only the rounded labels participate in live redraws. Exact byte counters
/// stay available to callers even when the visible text has not changed.
struct TrafficDisplay: Equatable, Sendable {
    let received: String
    let sent: String

    init(down: UInt64 = 0, up: UInt64 = 0) {
        received = Self.rate(down)
        sent = Self.rate(up)
    }

    private static func rate(_ bytes: UInt64) -> String {
        switch bytes {
        case 0..<512: return "0 KB/s"
        case 512..<1_048_576: return "\((bytes + 512) / 1024) KB/s"
        case 1_048_576..<1_073_741_824:
            return String(format: "%.1f MB/s", Double(bytes) / 1_048_576)
        default: return String(format: "%.1f GB/s", Double(bytes) / 1_073_741_824)
        }
    }
}

/// Rates and session totals from the active core.
@MainActor
@Observable
final class TrafficMonitor {
    private(set) var display = TrafficDisplay()
    private(set) var rxPerSec: Double = 0
    private(set) var txPerSec: Double = 0
    private(set) var upTotal: UInt64 = 0
    private(set) var downTotal: UInt64 = 0
    private(set) var vpnUpTotal: UInt64 = 0
    private(set) var vpnDownTotal: UInt64 = 0
    private(set) var tcpActive: UInt64 = 0
    private(set) var udpActive: UInt64 = 0

    private(set) var directUpTotal: UInt64 = 0
    private(set) var directDownTotal: UInt64 = 0

    func run(control: ControlAPIClient?) async {
        guard let control else { return }
        while !Task.isCancelled {
            do {
                for try await tick in control.trafficStream() {
                    guard !Task.isCancelled else { return }
                    apply(tick)
                }
            } catch {
                if Task.isCancelled { return }
            }
            updateRates(up: 0, down: 0)
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    private func updateRates(up: UInt64, down: UInt64) {
        rxPerSec = Double(down)
        txPerSec = Double(up)
        let next = TrafficDisplay(down: down, up: up)
        if display != next { display = next }
    }

    func apply(_ tick: ControlAPIClient.TrafficTick) {
        updateRates(up: tick.up, down: tick.down)
        upTotal = tick.upTotal
        downTotal = tick.downTotal
        directUpTotal = tick.directUp
        directDownTotal = tick.directDown
        vpnUpTotal = tick.vpnUp
        vpnDownTotal = tick.vpnDown
        tcpActive = tick.tcpActive
        udpActive = tick.udpActive
    }

    func reset() {
        apply(.init(up: 0, down: 0))
    }
}
#endif
