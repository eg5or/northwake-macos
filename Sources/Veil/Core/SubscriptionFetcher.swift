import Foundation
import Network
import os

/// Only canonical origins may be shown or retained. The rest of a redirected
/// link can grant access to the subscription, including its path and query.
enum SubscriptionRedirectIssue: LocalizedError, Equatable, Sendable {
    case approvalRequired(origin: String, destination: String)
    case blocked
    case tooMany

    var errorDescription: String? {
        switch self {
        case .approvalRequired: "Review the new subscription destination before continuing."
        case .blocked: "The subscription returned an unsafe redirect."
        case .tooMany: "The subscription redirected too many times."
        }
    }
}

/// Fetches a subscription URL and decodes it into servers + panel metadata.
enum SubscriptionFetcher {

    private static let log = Logger(subsystem: "io.github.eg5or.northwake.mac", category: "sub-fetch")

    /// A session that never caches. `URLSession.shared` keeps responses in the
    /// on-disk `URLCache` and serves them back whenever a panel or the CDN in
    /// front of it sends `Cache-Control: max-age` — so "refresh" kept returning
    /// the node list from hours ago, with the hosts the provider had already
    /// moved. The body is also a secret and has no business on disk.
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return config
    }

    // Always return the original 3xx. Never send Foundation's proposed
    // request, which can inherit device headers and a custom user agent.
    final class NoAutomaticRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session = URLSession(configuration: configuration(),
                                            delegate: NoAutomaticRedirect(), delegateQueue: nil)

    /// Drops whatever earlier builds left in the shared cache: subscription
    /// bodies fetched through `URLSession.shared`.
    static func purgeLegacyCache() {
        URLCache.shared.removeAllCachedResponses()
    }

    struct Result {
        var payload: SubscriptionPayload
        var metadata: SubscriptionMetadata

        var servers: [ProxyConfig] { payload.servers }
        var userinfo: SubscriptionUserinfo.Info? { metadata.userinfo }
        var profileTitle: String? { metadata.profileTitle }
        var announce: String? { metadata.announce }
    }

    /// Errors a panel can report through the HWID headers. They are surfaced as
    /// errors rather than swallowed, because the user has to do something.
    enum FetchError: LocalizedError {
        case invalidLink
        case maxDevicesReached
        case httpStatus(Int)
        case undecodableBody
        case tooLarge(Int64)

        var errorDescription: String? {
            switch self {
            case .invalidLink:
                return "Invalid subscription URL."
            case .maxDevicesReached:
                return "The panel refused this device: the subscription is at its device limit."
            case .httpStatus(let code):
                return "The subscription server answered with HTTP \(code)."
            case .undecodableBody:
                return "The subscription response was not text."
            case .tooLarge(let bytes):
                return "The subscription response is \(bytes) bytes, larger than the "
                    + "\(SubscriptionFetcher.maxBodyBytes)-byte limit."
            }
        }
    }

    /// A subscription is a few hundred kilobytes of nodes. Anything past this
    /// is a broken panel, a captive portal or a hostile response, and it is
    /// refused instead of being read into memory.
    static let maxBodyBytes: Int64 = 16 * 1024 * 1024

    /// Only the schemes a panel actually serves, and only with a host.
    /// `file://localhost/…` is otherwise a valid URL that `URLSession` will
    /// happily read.
    static func subscriptionURL(_ urlString: String) -> URL? {
        guard let url = URL(string: urlString), origin(url) != nil else { return nil }
        return url
    }

    /// Keep IDNs in ASCII and IPv6 literals bracketed. URL.host on macOS
    /// removes the brackets, making a non-default port ambiguous.
    static func origin(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
              let host = parts.encodedHost?.lowercased(), !host.isEmpty,
              host.utf8.count <= 255 else { return nil }
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), !host.contains("%"),
                  IPv6Address(String(host.dropFirst().dropLast())) != nil else { return nil }
        } else {
            guard host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) })
            else { return nil }
        }

        // Foundation can report nil for both a missing port and a port
        // that is empty or overflows Int. Inspect only the authority.
        let authority = url.absoluteString.dropFirst(scheme.count + 3).prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains("@") else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        if let colon = authority.lastIndex(of: ":"), !authority[colon...].contains("]") {
            let digits = authority[authority.index(after: colon)...]
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let explicit = UInt16(digits), explicit > 0, parts.port == Int(explicit) else { return nil }
        } else if parts.port != nil {
            return nil
        }
        let port = parts.port ?? defaultPort
        let suffix = port == defaultPort ? "" : ":\(port)"
        return "\(scheme)://\(host)\(suffix)"
    }

    static let maxRedirects = 5

    typealias CurrentCheck = @MainActor @Sendable () -> Bool
    typealias Transport = @Sendable (URLRequest) async throws -> (URL, URLResponse)

    private static func anonymousRequest(_ url: URL, like initial: URLRequest) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: initial.cachePolicy,
                                 timeoutInterval: initial.timeoutInterval)
        request.setValue("Northwake", forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        return request
    }

    /// Keep the provider profile only on the initial HTTPS origin. A plain
    /// HTTP start or a change of origin drops it permanently, even on return.
    static func download(_ initial: URLRequest, trustedRedirectOrigins: [String],
                         isCurrent: @escaping CurrentCheck,
                         transport: Transport) async throws -> (URL, HTTPURLResponse) {
        guard let startURL = initial.url, let start = origin(startURL) else {
            throw SubscriptionRedirectIssue.blocked
        }
        var anonymous = startURL.scheme?.lowercased() != "https"
        var request = anonymous ? anonymousRequest(startURL, like: initial) : initial
        for hop in 0...maxRedirects {
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            let file: URL, response: URLResponse
            do {
                (file, response) = try await transport(request)
            } catch let error as URLError {
                // URLSession puts the full link in userInfo, sometimes even
                // inside the localized message. Only the code is needed.
                throw URLError(error.code)
            }
            var handingOffFile = false
            defer { if !handingOffFile { try? FileManager.default.removeItem(at: file) } }
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse, let currentURL = request.url,
                  let current = origin(currentURL), let responseURL = http.url,
                  origin(responseURL) == current else { throw SubscriptionRedirectIssue.blocked }
            guard [301, 302, 303, 307, 308].contains(http.statusCode) else {
                handingOffFile = true
                return (file, http)
            }
            guard hop < maxRedirects else { throw SubscriptionRedirectIssue.tooMany }
            guard let value = http.value(forHTTPHeaderField: "Location"), !value.isEmpty,
                  let next = URL(string: value, relativeTo: responseURL)?.absoluteURL,
                  let target = origin(next),
                  next.scheme?.lowercased() == "https" || current == target else {
                throw SubscriptionRedirectIssue.blocked
            }
            if target != start {
                guard trustedRedirectOrigins.contains(target) else {
                    throw SubscriptionRedirectIssue.approvalRequired(origin: start, destination: target)
                }
                anonymous = true
            }
            if anonymous {
                request = anonymousRequest(next, like: initial)
            } else {
                request.url = next
            }
        }
        throw SubscriptionRedirectIssue.tooMany
    }

    /// - Parameters:
    ///   - hwid: identifier to present, or nil to send none.
    ///   - userAgent: override for panels with custom Response Rules. When nil,
    ///     automatic mode probes with the Happ preset first and uses it if the
    ///     panel returns a full config; otherwise it falls back to Northwake's own
    ///     User-Agent.
    static func fetch(_ urlString: String,
                      transport: @escaping Transport = { try await session.download(for: $0) },
                      hwid: String? = nil,
                      userAgent: String? = nil,
                      trustedRedirectOrigins: [String] = [],
                      isCurrent: @escaping CurrentCheck = { true }) async throws -> Result {
        guard let url = subscriptionURL(urlString) else { throw FetchError.invalidLink }
        func load(_ agent: String?) async throws -> Result {
            try await fetchOnce(url, hwid: hwid, userAgent: agent,
                                trustedRedirectOrigins: trustedRedirectOrigins,
                                isCurrent: isCurrent, transport: transport)
        }
        // On HTTP both profiles would be stripped. Avoid sending the same
        // cleartext subscription path twice in automatic mode.
        guard url.scheme?.lowercased() == "https" else { return try await load(nil) }
        let explicit = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return try await load(explicit)
        }
        return try await fetchAutomatic(
            preferred: {
                guard let preset = SubscriptionRequestProfile.xrayJSON.presetUserAgent else {
                    throw FetchError.undecodableBody
                }
                return try await load(preset)
            },
            fallback: {
                try await load(nil)
            }
        )
    }

    static func fetchAutomatic(
        preferred: () async throws -> Result,
        fallback: () async throws -> Result
    ) async throws -> Result {
        do {
            let result = try await preferred()
            if result.payload.format.isFullConfig && !result.payload.servers.isEmpty {
                return result
            }
            log.info("automatic probe did not return a full config (format=\(result.payload.format.rawValue, privacy: .public)); retrying with Northwake User-Agent")
        } catch let issue as SubscriptionRedirectIssue {
            throw issue
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch FetchError.maxDevicesReached {
            throw FetchError.maxDevicesReached
        } catch {
            log.info("automatic probe failed, retrying with the default User-Agent")
        }
        try Task.checkCancellation()
        return try await fallback()
    }

    private static func fetchOnce(_ url: URL,
                                  hwid: String? = nil,
                                  userAgent: String? = nil,
                                  trustedRedirectOrigins: [String],
                                  isCurrent: @escaping CurrentCheck,
                                  transport: Transport) async throws -> Result {
        var request = URLRequest(url: url,
                                 cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 20)
        if url.scheme?.lowercased() == "https" {
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            request.setValue(DeviceInfo.userAgent(override: userAgent),
                             forHTTPHeaderField: "User-Agent")
            request.setValue(DeviceInfo.osName, forHTTPHeaderField: "X-Device-OS")
            request.setValue(DeviceInfo.osVersion, forHTTPHeaderField: "X-Ver-OS")
            request.setValue(DeviceInfo.model, forHTTPHeaderField: "X-Device-Model")
            if let hwid, !hwid.isEmpty {
                request.setValue(hwid, forHTTPHeaderField: "X-Hwid")
            }
        }

        let (fileURL, http) = try await download(request, trustedRedirectOrigins: trustedRedirectOrigins,
                                                 isCurrent: isCurrent, transport: transport)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let metadata = RemnawaveHeaders.parse(http.allHeaderFields)
        if metadata.hwidStatus == .maxDevicesReached {
            throw FetchError.maxDevicesReached
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FetchError.httpStatus(http.statusCode)
        }
        if let declared = http.value(forHTTPHeaderField: "Content-Length"),
           let length = Int64(declared), length > maxBodyBytes {
            throw FetchError.tooLarge(length)
        }

        // The body went to a temporary file rather than into memory, so an
        // oversized response costs disk, not the app. Check the real size
        // before reading it in.
        if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let number = attributes[.size] as? NSNumber,
           number.int64Value > SubscriptionFetcher.maxBodyBytes {
            throw FetchError.tooLarge(number.int64Value)
        }
        let data = try Data(contentsOf: fileURL)

        // Panels have been known to send Latin-1 in the node names.
        guard let body = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) else {
            throw FetchError.undecodableBody
        }

        let payload = BalancerGrouper.applied(to: SubscriptionPayloadParser.parse(body))

        return Result(payload: payload, metadata: metadata)
    }

    /// Decode a subscription body that may be base64-wrapped or plain text.
    /// Kept for the "paste a subscription body" path in the add sheet.
    static func decode(_ body: String) -> [ProxyConfig] {
        SubscriptionPayloadParser.parse(body).servers
    }
}
