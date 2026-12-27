#if os(macOS)
import XCTest
import Observation
@testable import Veil

@MainActor
final class TrafficMonitorTests: XCTestCase {

    func test64BitTotalsAndReset() {
        let monitor = TrafficMonitor()
        let total = UInt64(UInt32.max) + 10
        monitor.apply(.init(up: 10, down: 20, upTotal: total, downTotal: total, directUp: 100))
        XCTAssertEqual(monitor.upTotal, total)
        XCTAssertEqual(monitor.directUpTotal, 100)
        monitor.reset()
        XCTAssertEqual(monitor.downTotal, 0)
        XCTAssertEqual(monitor.rxPerSec, 0)
        XCTAssertEqual(monitor.directUpTotal, 0)
    }

    func testApplyControlAPITrafficTickUpdatesRatesAndTotals() throws {
        let json = #"{"up":1200,"down":4800,"upTotal":50000,"downTotal":250000,"vpnUp":40000,"vpnDown":200000,"directUp":10000,"directDown":50000,"tcpActive":7,"udpActive":2}"#
        let tick = try XCTUnwrap(ControlAPIClient.parseTrafficTick(Data(json.utf8)))
        let monitor = TrafficMonitor()
        monitor.apply(tick)
        XCTAssertEqual(monitor.txPerSec, 1200)
        XCTAssertEqual(monitor.rxPerSec, 4800)
        XCTAssertEqual(monitor.upTotal, 50000)
        XCTAssertEqual(monitor.downTotal, 250000)
        XCTAssertEqual(monitor.vpnUpTotal, 40000)
        XCTAssertEqual(monitor.vpnDownTotal, 200000)
        XCTAssertEqual(monitor.tcpActive, 7)
        XCTAssertEqual(monitor.udpActive, 2)
    }
    func testDisplayUnitsAndRounding() {
        XCTAssertEqual(TrafficDisplay(down: 511).received, "0 KB/s")
        XCTAssertEqual(TrafficDisplay(down: 512).received, "1 KB/s")
        XCTAssertEqual(TrafficDisplay(up: 1536).sent, "2 KB/s")
        XCTAssertEqual(TrafficDisplay(down: 1_048_576).received, "1.0 MB/s")
        XCTAssertEqual(TrafficDisplay(up: 1_073_741_824).sent, "1.0 GB/s")
    }

    func testIdenticalVisibleRatesDoNotInvalidateDisplay() {
        let monitor = TrafficMonitor()
        monitor.apply(.init(up: 1500, down: 1024))
        withObservationTracking {
            _ = monitor.display
        } onChange: {
            XCTFail("Rounding-equivalent updates invalidated the display")
        }
        monitor.apply(.init(up: 1501, down: 1100, upTotal: 7_000_000))
        XCTAssertEqual(monitor.txPerSec, 1501)
        XCTAssertEqual(monitor.rxPerSec, 1100)
        XCTAssertEqual(monitor.upTotal, 7_000_000)
    }

    func testChangedLabelUpdatesBothRatesAndResetClearsThem() {
        let monitor = TrafficMonitor()
        monitor.apply(.init(up: 9000, down: 10000))
        XCTAssertEqual(monitor.display.sent, "9 KB/s")
        XCTAssertEqual(monitor.display.received, "10 KB/s")
        monitor.reset()
        XCTAssertEqual(monitor.display, TrafficDisplay())
    }

}
#endif
