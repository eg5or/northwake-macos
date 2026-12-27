import Foundation
import XCTest
import os
@testable import Veil

@MainActor
final class SubscriptionRedirectTransportTests: XCTestCase {
    private let start = "https://panel.invalid/subscription/test-only"

    /// A deterministic transport. No request goes to URLSession or the network.
    private final class Script: Sendable {
        typealias Step = (status: Int, location: String?)
        let steps: [Step]
        private let recorded = OSAllocatedUnfairLock(initialState: [(URLRequest, URL)]())

        init(_ steps: [Step]) { self.steps = steps }
        var requests: [URLRequest] { recorded.withLock { $0.map(\.0) } }
        var files: [URL] { recorded.withLock { $0.map(\.1) } }

        func send(_ request: URLRequest) throws -> (URL, URLResponse) {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let i = recorded.withLock { entries in
                entries.append((request, file))
                return entries.count - 1
            }
            guard i < steps.count, let url = request.url else { throw URLError(.badServerResponse) }
            let step = steps[i]
            let headers = step.location.map { ["Location": $0] }
            let response = HTTPURLResponse(url: url, statusCode: step.status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            try Data("fixture".utf8).write(to: file)
            return (file, response)
        }
    }

    private func run(_ script: Script, from source: String? = nil, trusted: [String] = [],
                     current: @escaping SubscriptionFetcher.CurrentCheck = { true }) async throws {
        var request = URLRequest(url: URL(string: source ?? start)!)
        for key in ["User-Agent", "X-Hwid", "X-Device-OS", "X-Ver-OS", "X-Device-Model",
                    "Authorization", "Cookie", "Referer"] {
            request.setValue("test-only", forHTTPHeaderField: key)
        }
        let (file, response) = try await SubscriptionFetcher.download(
            request, trustedRedirectOrigins: trusted, isCurrent: current,
            transport: { try script.send($0) })
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: file), Data("fixture".utf8))
    }

    private func assertCleanup(_ script: Script, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(script.files.contains { FileManager.default.fileExists(atPath: $0.path) },
                       file: file, line: line)
    }

    func testCanonicalOriginsKeepIPv6BracketsIDNAAndExactPort() throws {
        for (link, expected) in [
            ("https://[2001:DB8::1]:8443/private", "https://[2001:db8::1]:8443"),
            ("https://[::1]:443/?next=:8443", "https://[::1]"),
            ("http://[::1]/:8443", "http://[::1]"),
            ("HTTPS://BÜCHER.invalid:443/path?x=1", "https://xn--bcher-kva.invalid"),
            ("http://PANEL.invalid:80/", "http://panel.invalid"),
            ("https://panel.invalid:65535#", "https://panel.invalid:65535"),
        ] {
            let url = try XCTUnwrap(SubscriptionFetcher.subscriptionURL(link))
            XCTAssertEqual(SubscriptionFetcher.origin(url), expected)
            let canonical = try XCTUnwrap(URL(string: expected))
            XCTAssertEqual(SubscriptionFetcher.origin(canonical), expected)
        }
    }

    func testInvalidInitialAddressCannotSendARequestOrLeakThroughAnError() async throws {
        for authority in ["panel.invalid:", "panel.invalid:0", "panel.invalid:65536",
                          "panel.invalid:999999999999999999999999", "panel.invalid:-1",
                          "panel.invalid:abc", "[::1]:", "[::1]:65536", "user@panel.invalid",
                          "user:pass@panel.invalid", ":pass@panel.invalid", "@panel.invalid"] {
            let link = "https://\(authority)/private-marker"
            let script = Script([])
            do {
                _ = try await SubscriptionFetcher.fetch(link, transport: { try script.send($0) })
                XCTFail("Expected invalid link")
            } catch SubscriptionFetcher.FetchError.invalidLink {
                XCTAssertNil(SubscriptionFetcher.subscriptionURL(link))
            } catch {
                XCTAssertFalse(String(reflecting: error).contains("private-marker"))
                XCTFail("Unexpected error type")
            }
            XCTAssertTrue(script.requests.isEmpty)
        }
    }

    func testNetworkErrorPreservesCodeButNotTheFailingPrivateURL() async throws {
        do {
            _ = try await SubscriptionFetcher.fetch(start, transport: { request in
                throw URLError(.cannotConnectToHost, userInfo: [
                    NSURLErrorFailingURLStringErrorKey: request.url!.absoluteString,
                    NSLocalizedDescriptionKey: "Network failure at private-marker",
                ])
            }, userAgent: "test-only")
            XCTFail("Expected network failure")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
            XCTAssertNil(error.failingURL)
            XCTAssertNil((error as NSError).userInfo[NSURLErrorFailingURLStringErrorKey])
            XCTAssertFalse(error.localizedDescription.contains("private-marker"))
        }
    }

    func testPlainHTTPUsesAnonymousHeadersThroughoutRedirects() async throws {
        let script = Script([(301, "/same"), (302, "https://panel.invalid/upgraded"), (200, nil)])
        try await run(script, from: "http://panel.invalid/subscription", trusted: ["https://panel.invalid"])
        XCTAssertEqual(script.requests.count, 3)
        for request in script.requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Northwake")
            for key in ["X-Hwid", "X-Device-OS", "X-Ver-OS", "X-Device-Model",
                        "Authorization", "Cookie", "Referer"] {
                XCTAssertNil(request.value(forHTTPHeaderField: key), key)
            }
        }
        assertCleanup(script)
    }

    func testHTTPDoesNotRetryAnIdenticalAnonymousRequest() async throws {
        for agent: String? in [nil, "private-agent"] {
            let script = Script([(403, nil)])
            do {
                _ = try await SubscriptionFetcher.fetch("http://panel.invalid/subscription",
                    transport: { try script.send($0) }, hwid: "private-hwid", userAgent: agent)
                XCTFail("Expected HTTP failure")
            } catch SubscriptionFetcher.FetchError.httpStatus(403) {}
            XCTAssertEqual(script.requests.count, 1)
            let first = try XCTUnwrap(script.requests.first)
            XCTAssertEqual(first.value(forHTTPHeaderField: "User-Agent"), "Northwake")
            XCTAssertNil(first.value(forHTTPHeaderField: "X-Hwid"))
            assertCleanup(script)
        }
    }

    func testHTTPSFallbackCannotCarryDeviceHeadersToAnApprovedMirror() async throws {
        let script = Script([(403, nil), (302, "https://[2001:db8::1]:8443/deploy"), (403, nil)])
        do {
            _ = try await SubscriptionFetcher.fetch(start, transport: { try script.send($0) },
                hwid: "private-hwid", trustedRedirectOrigins: ["https://[2001:db8::1]:8443"])
            XCTFail("Expected HTTP failure")
        } catch SubscriptionFetcher.FetchError.httpStatus(403) {}
        XCTAssertEqual(script.requests.count, 3)
        XCTAssertTrue(script.requests.prefix(2).allSatisfy {
            $0.value(forHTTPHeaderField: "X-Hwid") == "private-hwid"
        })
        let last = try XCTUnwrap(script.requests.last)
        XCTAssertEqual(last.value(forHTTPHeaderField: "User-Agent"), "Northwake")
        XCTAssertNil(last.value(forHTTPHeaderField: "X-Hwid"))
        assertCleanup(script)
    }

    func testSessionDoesNotUseCachedCredentialsCookiesOrFollowProposedRedirect() {
        let config = SubscriptionFetcher.configuration()
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let original = URL(string: start)!
        let proposed = URLRequest(url: URL(string: "https://new.invalid/path")!)
        let response = HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil,
                                       headerFields: ["Location": proposed.url!.absoluteString])!
        let calls = OSAllocatedUnfairLock(initialState: [Bool]())
        let task = session.downloadTask(with: original)
        SubscriptionFetcher.NoAutomaticRedirect().urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: proposed
        ) { request in calls.withLock { $0.append(request == nil) } }
        XCTAssertEqual(calls.withLock { $0 }, [true])
    }

    func testSameOriginRelativeHopsKeepProviderProfileAndCleanTemporaryFiles() async throws {
        let script = Script([(301, "../v2/path"), (303, "https://PANEL.invalid:443/finish"), (200, nil)])
        try await run(script)
        XCTAssertEqual(script.requests.count, 3)
        XCTAssertEqual(script.requests[1].url?.path, "/v2/path")
        XCTAssertTrue(script.requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Hwid") == "test-only" })
        assertCleanup(script)
    }

    func testAnotherHostOrPortRequiresExactOriginAndNoSecondRequest() async throws {
        for destination in ["https://panel.invalid:444", "https://mirror.invalid",
                            "https://branch.panel.invalid", "https://panel.invalid.other.invalid"] {
            let script = Script([(307, destination + "/private?secret=hidden#test")])
            do {
                try await run(script, trusted: ["https://other.invalid", "https://panel.invalid:445"])
                XCTFail("Expected a consent requirement")
            } catch let issue as SubscriptionRedirectIssue {
                XCTAssertEqual(issue, .approvalRequired(origin: "https://panel.invalid", destination: destination))
                XCTAssertFalse(issue.localizedDescription.contains("private"))
                XCTAssertFalse(issue.localizedDescription.contains("hidden"))
            }
            XCTAssertEqual(script.requests.count, 1)
            assertCleanup(script)
        }
    }

    func testApprovedDestinationGetsNoDeviceOrCustomHeadersEvenOnReturn() async throws {
        let script = Script([(308, "//cdn.invalid/data"), (302, "./more"),
                             (302, "https://panel.invalid/final"), (200, nil)])
        try await run(script, trusted: ["https://cdn.invalid"])
        XCTAssertEqual(script.requests.count, 4)
        for next in script.requests.dropFirst() {
            XCTAssertEqual(next.value(forHTTPHeaderField: "User-Agent"), "Northwake")
            for key in ["X-Hwid", "X-Device-OS", "X-Ver-OS", "X-Device-Model",
                        "Authorization", "Cookie", "Referer"] {
                XCTAssertNil(next.value(forHTTPHeaderField: key), key)
            }
        }
        assertCleanup(script)
    }

    func testTrustDoesNotExtendToTheNextHost() async throws {
        let script = Script([(301, "https://cdn.invalid/1"), (302, "https://other.invalid/2")])
        do {
            try await run(script, trusted: ["https://cdn.invalid"])
            XCTFail("Another destination requires review")
        } catch let issue as SubscriptionRedirectIssue {
            XCTAssertEqual(issue, .approvalRequired(origin: "https://panel.invalid", destination: "https://other.invalid"))
        }
        XCTAssertEqual(script.requests.count, 2)
        assertCleanup(script)
    }

    func testRefuseDowngradeUserInfoLocalSchemesAndMissingLocation() async throws {
        let unsafe: [String?] = ["http://panel.invalid/x", "http://cdn.invalid/x", "file:///test",
                                 "https://user:test@panel.invalid/path", "data:text/plain,foo",
                                 "//user@panel.invalid/path", "//panel.invalid:65536/path",
                                 "https://[::1]:999999999999999999999999/path", nil]
        for target in unsafe {
            let script = Script([(302, target)])
            do {
                try await run(script, trusted: ["http://panel.invalid", "http://cdn.invalid"])
                XCTFail("Expected to refuse the redirect")
            } catch let issue as SubscriptionRedirectIssue {
                XCTAssertEqual(issue, .blocked)
            }
            XCTAssertEqual(script.requests.count, 1)
            assertCleanup(script)
        }
    }

    func testARepeatedRedirectStopsAndCleansUp() async throws {
        let script = Script(Array(repeating: (302, "/again"), count: SubscriptionFetcher.maxRedirects + 1))
        do {
            try await run(script)
            XCTFail("Expected a bounded chain")
        } catch let issue as SubscriptionRedirectIssue {
            XCTAssertEqual(issue, .tooMany)
        }
        XCTAssertEqual(script.requests.count, SubscriptionFetcher.maxRedirects + 1)
        assertCleanup(script)
    }

    func testSupersededSubscriptionDoesNotSendNextRequest() async throws {
        let script = Script([(302, "https://cdn.invalid/file")])
        do {
            try await run(script, trusted: ["https://cdn.invalid"], current: { script.requests.isEmpty })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(script.requests.count, 1)
        assertCleanup(script)
    }

    func testNoAutomaticRetryOnConsentFailureOrCancellation() async {
        await Self.checkNoRetry()
    }

    private nonisolated static func checkNoRetry() async {
        var retries = 0
        for reason: Error in [SubscriptionRedirectIssue.blocked, SubscriptionRedirectIssue.tooMany,
                              SubscriptionRedirectIssue.approvalRequired(origin: "https://a.invalid",
                                                                         destination: "https://b.invalid"),
                              URLError(.cancelled), CancellationError()] {
            do {
                _ = try await SubscriptionFetcher.fetchAutomatic(
                    preferred: { throw reason },
                    fallback: { retries += 1; throw URLError(.badServerResponse) })
                XCTFail("Expected failure")
            } catch {
                XCTAssertTrue(error is SubscriptionRedirectIssue || error is CancellationError
                                || (error as? URLError)?.code == .cancelled)
            }
        }
        XCTAssertEqual(retries, 0)
    }
}
