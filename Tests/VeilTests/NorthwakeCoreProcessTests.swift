import Foundation
import XCTest
@testable import Veil

final class NorthwakeCoreProcessTests: XCTestCase {
    @MainActor
    func testSupersedingSwitchStillWaitsForTheOutgoingChild() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("child")
        let ready = folder.appendingPathComponent("child.ready")
        let release = folder.appendingPathComponent("child.release")
        // A local stand-in for a child still releasing its listeners. No socket,
        // helper or real profile is involved. It exits on its own if the test dies.
        let script = """
        #!/bin/sh
        trap '' TERM
        printf '%s' "$3" > "$0.path"
        /bin/mv "$0.path" "$0.ready" || exit 1
        count=0
        while [ -f "$0" ] && [ ! -f "$0.release" ] && [ "$count" -lt 200 ]; do
            /bin/sleep 0.025
            count=$((count + 1))
        done
        """
        XCTAssertTrue(files.createFile(atPath: stub.path, contents: Data(script.utf8),
                                       attributes: [.posixPermissions: 0o700]))
        let core = CoreProcess()
        defer {
            try? Data().write(to: release)
            core.stop()
        }
        core.onExit = { _ in XCTFail("An intentional stop triggered an unexpected-exit callback") }
        try core.start(configData: Data("{}".utf8), binary: stub)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !files.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let configPath = try String(contentsOf: ready, encoding: .utf8)
        XCTAssertTrue(files.fileExists(atPath: configPath))
        let outgoing = try XCTUnwrap(core.beginStop())
        XCTAssertFalse(files.fileExists(atPath: configPath))
        let stopped = await ConnectionManager.onTransport { outgoing.waitForExit(timeout: 0.02) }
        XCTAssertFalse(stopped)
        XCTAssertTrue(core.beginStop() === outgoing)
        XCTAssertThrowsError(try core.start(configData: Data(), binary: URL(fileURLWithPath: "/usr/bin/true"))) {
            XCTAssertTrue($0 is CoreProcess.LaunchError)
        }

        try Data().write(to: release)
        let finished = await ConnectionManager.onTransport { outgoing.waitForExit() }
        XCTAssertTrue(finished)
        XCTAssertTrue(outgoing.waitForExit(timeout: 0))
        let exited = expectation(description: "Only the new child's natural exit is delivered")
        core.onExit = { status in
            XCTAssertEqual(status, 0)
            exited.fulfill()
        }
        try core.start(configData: Data("{}".utf8), binary: URL(fileURLWithPath: "/usr/bin/true"))
        await fulfillment(of: [exited], timeout: 2)
        XCTAssertNil(core.beginStop())
    }

    @MainActor
    func testLaunchFailureDoesNotLeaveAnUnsignalledWait() async throws {
        let core = CoreProcess()
        XCTAssertNil(core.beginStop())
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try core.start(configData: Data("{}".utf8), binary: absent))
        XCTAssertNil(core.beginStop())
        let exited = expectation(description: "A retry can start")
        core.onExit = { _ in exited.fulfill() }
        try core.start(configData: Data("{}".utf8), binary: URL(fileURLWithPath: "/usr/bin/true"))
        await fulfillment(of: [exited], timeout: 2)
        XCTAssertFalse(core.isRunning)
    }
}
