import Foundation
import Darwin

/// Strips secrets out of anything that leaves the app: system log lines, the
/// in-app log view and the diagnostics export.
///
/// Subscription URLs are bearer credentials — the path segment *is* the token
/// for every panel Northwake talks to — so a URL is never logged whole. The same
/// goes for the HWID, UUIDs, passwords and pre-shared keys that live inside a
/// share link or a core config.
enum Redaction {

    /// Placeholder written in place of a secret.
    static let placeholder = "<redacted>"

    // MARK: - URLs

    /// Keeps only the parts of a URL that are useful in a log — scheme, host
    /// and port — and drops the path, query, fragment and any userinfo.
    ///
    ///     https://panel.example.com:8443/sub/abc123?hwid=x
    ///     -> https://panel.example.com:8443/<redacted>
    static func url(_ string: String) -> String {
        guard let components = URLComponents(string: string),
              let host = components.host, !host.isEmpty else {
            return placeholder
        }
        let scheme = components.scheme ?? "https"
        var result = "\(scheme)://\(host)"
        if let port = components.port { result += ":\(port)" }
        let hasTail = !(components.path.isEmpty || components.path == "/")
            || components.query != nil
            || components.fragment != nil
        if hasTail { result += "/\(placeholder)" }
        return result
    }

    // MARK: - Identifiers

    /// Renders an identifier as a short fingerprint: enough to correlate two
    /// log lines, not enough to reuse the value.
    ///
    ///     3F2504E0-4F89-11D3-9A0C-0305E82C3301 -> 3F25…3301
    static func fingerprint(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "<none>" }
        guard value.count > 12 else { return placeholder }
        return "\(value.prefix(4))…\(value.suffix(4))"
    }

    // MARK: - Free-form text

    /// Redacts every secret-looking substring in a block of text. Used for the
    /// core's own log output and for the diagnostics export, where the content
    /// is not under our control.
    ///
    /// `knownSecrets` are literal values (subscription URLs, HWIDs, UUIDs held
    /// in memory) that are replaced first, before the heuristics run.
    static func text(_ input: String, knownSecrets: [String] = []) -> String {
        var output = input

        var seen = Set<String>()
        let filteredSecrets = knownSecrets.filter { secret in
            secret.count >= 6 && seen.insert(secret).inserted
        }.sorted { $0.count > $1.count }

        for secret in filteredSecrets {
            output = output.replacingOccurrences(of: secret, with: placeholder)
        }

        output = replaceURLs(in: output)
        output = replace(in: output, regex: authHeaderRegex,
                         template: "$1$2\(placeholder)")
        output = replace(in: output, regex: sensitiveAssignmentRegex,
                         template: "$1$2\(placeholder)")
        output = replace(in: output, regex: uuidRegex, template: placeholder)
        output = replace(in: output, regex: longTokenRegex, template: placeholder)
        return output
    }

    /// Clipboard exports need stronger masking than the local log viewer.
    /// Strip complete links before a host alias or a known secret can split them.
    static func sharedText(_ input: String, knownSecrets: [String] = []) -> String {
        var output = input.replacingOccurrences(of: #"\/"#, with: "/")
        output = replace(in: output, regex: sharedURLRegex, template: placeholder)
        output = replace(in: output, regex: queryRegex, template: "?\(placeholder)")
        output = replace(in: output, regex: endpointFieldRegex, template: "$1\(placeholder)")
        // Validate candidates locally so a timestamp like 09:10:05 survives.
        let source = output
        let full = NSRange(source.startIndex..., in: source)
        for match in ipv6Candidate.matches(in: source, range: full).reversed() {
            guard let address = Range(match.range(at: 1), in: source),
                  let range = Range(match.range, in: output) else { continue }
            var bytes = in6_addr()
            if inet_pton(AF_INET6, String(source[address]), &bytes) == 1 {
                output.replaceSubrange(range, with: placeholder)
            }
        }
        output = replace(in: output, regex: ipv4Regex, template: placeholder)
        output = replace(in: output, regex: domainRegex, template: placeholder)
        return text(output, knownSecrets: knownSecrets)
    }

    // A previous sanitization pass may have masked only the host. Include
    // bracketed placeholders so the remaining path is removed in full.
    private static let sharedURLRegex = try! NSRegularExpression(
        pattern: #"[a-zA-Z][a-zA-Z0-9+.-]*://(?:<[^<>\r\n]+>|[^\s"'<>])+"#
    )
    private static let ipv6Candidate = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-f0-9:])([a-f0-9:]{0,39}:[a-f0-9:]{1,39}(?:\.\d{1,3}){0,3})(?:%[\w.-]+)?"#
    )
    private static let ipv4Regex = try! NSRegularExpression(
        pattern: #"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?!\d)"#
    )
    private static let domainRegex = try! NSRegularExpression(
        pattern: #"(?i)(?<![\w.-])(?:[\w-]+\.)+[a-z][a-z0-9-]+(?![\w-])"#
    )
    private static let queryRegex = try! NSRegularExpression(
        pattern: #"\?[^\s"'<>?]*=[^\s"'<>]+"#
    )
    private static let endpointFieldRegex = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:sni|server[-_]?name|host|address|short[-_]?id|sid|pbk|spx|username|access[-_]?token|client[-_]?secret)["']?\s*[:=]\s*["']?)[^\s"',;}]+"#
    )

    /// Keeps generic macOS hardware-port service names readable while masking
    /// user-renamed or corporate network service names (e.g. "iPhone de Jean").
    static func safeServiceLabel(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "<none>" }
        if standardServiceNames.contains(trimmed) { return trimmed }
        if trimmed.hasPrefix("USB ") && trimmed.hasSuffix(" LAN") { return trimmed }
        if trimmed.hasPrefix("Thunderbolt ") && trimmed.contains("Ethernet") { return trimmed }
        return "custom-service-\(shortHash(trimmed))"
    }

    /// Short deterministic 4-hex digest for report-local anonymization labels.
    static func shortHash(_ value: String) -> String {
        // FNV-1a 32-bit: stable across launches, zero dependencies, non-reversible for short labels.
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16_777_619
        }
        return String(format: "%04x", hash & 0xFFFF)
    }

    // MARK: - Patterns

    private static let standardServiceNames: Set<String> = [
        "Wi-Fi",
        "Ethernet",
        "Built-in Ethernet",
        "Thunderbolt Bridge",
        "Thunderbolt Ethernet",
        "Bluetooth PAN",
        "iPhone USB",
        "iPad USB",
        "AX88179A",
    ]

    /// `scheme://…` up to the first whitespace or quote.
    private static let urlRegex = try? NSRegularExpression(
        pattern: "[a-zA-Z][a-zA-Z0-9+.-]*://[^\\s\"'<>`]+"
    )

    /// `Authorization: Bearer <token>`, `Authorization: Basic <b64>`, etc.
    /// Handled before `sensitiveAssignmentRegex` so the credential after the
    /// scheme space is not left behind.
    private static let authHeaderRegex = try? NSRegularExpression(
        pattern: "(?i)(\"?(?:proxy-)?authorization\"?)(\\s*[:=]\\s*\"?(?:bearer|basic|token|digest)\\s+)([^\\s\",;}]+)"
    )

    /// `password: xxx`, `token=xxx`, `"uuid" : "xxx"` and friends. Group 1 is
    /// the key, group 2 the separator, so the shape of the line survives.
    /// Excludes `Authorization: Bearer/Basic/Token/Digest <cred>` already
    /// handled by `authHeaderRegex`.
    private static let sensitiveAssignmentRegex = try? NSRegularExpression(
        pattern: "(?i)(\"?(?:password|passwd|pass|token|secret|api[-_]?key|"
            + "(?:proxy-)?authorization(?!\\s*[:=]\\s*\"?(?:bearer|basic|token|digest)\\s+)|"
            + "auth|hwid|device[-_]?id|uuid|user[-_]?id|psk|pre[-_]?shared[-_]?key|"
            + "private[-_]?key|privatekey|seed)\"?)(\\s*[:=]\\s*\"?)([^\\s\",;}]+)"
    )

    private static let uuidRegex = try? NSRegularExpression(
        pattern: "\\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\\b"
    )

    /// A long run of base64url/hex characters — subscription tokens, Reality
    /// keys, short IDs. Short enough words are left alone so prose survives.
    private static let longTokenRegex = try? NSRegularExpression(
        pattern: "\\b[A-Za-z0-9_-]{28,}\\b"
    )

    private static func replaceURLs(in input: String) -> String {
        guard let regex = urlRegex else { return input }
        let full = NSRange(input.startIndex..<input.endIndex, in: input)
        var output = input
        // Walk matches back-to-front so earlier ranges stay valid.
        for match in regex.matches(in: input, range: full).reversed() {
            guard let range = Range(match.range, in: input) else { continue }
            let redacted = url(String(input[range]))
            guard let outRange = Range(match.range, in: output) else { continue }
            output.replaceSubrange(outRange, with: redacted)
        }
        return output
    }

    private static func replace(in input: String, regex: NSRegularExpression?, template: String) -> String {
        guard let regex else { return input }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }
}
