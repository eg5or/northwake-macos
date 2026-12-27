#if os(macOS)
import XCTest
@testable import Veil

final class RouteTargetPolicyTests: XCTestCase {
    private typealias Builder = VeilCoreProfileBuilder
    private typealias Failure = Builder.RouteTargetError
    private let main = ProxyConfig(name: "Main", proto: .http, address: "primary.test", port: 443)
    private let other = ProxyConfig(name: "Other", proto: .http, address: "secondary.test", port: 443)

    private func data(_ settings: AppSettings, _ servers: [ProxyConfig], tun: Bool = true) throws -> Data {
        try Builder.jsonData(active: main, allServers: servers, settings: settings,
                             ports: InboundPorts(), includeTun: tun, controlPort: 0, controlSecret: "")
    }

    private func assertRefused(_ expected: Failure, _ settings: AppSettings, _ servers: [ProxyConfig],
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try Builder.validateRouteTargets(allServers: servers, settings: settings),
                             file: file, line: line) { error in
            XCTAssertEqual(error as? Failure, expected, file: file, line: line)
        }
        for tun in [true, false] {
            XCTAssertThrowsError(try data(settings, servers, tun: tun), file: file, line: line) { error in
                XCTAssertEqual(error as? Failure, expected, file: file, line: line)
            }
        }
    }

    private func groupSettings(_ group: ServerGroup) -> AppSettings {
        var settings = AppSettings()
        settings.serverGroups = [group]
        settings.customRules = [RoutingRule(target: .group(group.id), domains: ["private.test"])]
        return settings
    }

    private func outbound(_ settings: AppSettings, _ servers: [ProxyConfig]) throws -> String? {
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: data(settings, servers)) as? [String: Any])
        let options = try XCTUnwrap(config["options"] as? [String: Any])
        let rules = try XCTUnwrap(options["routingRules"] as? [[String: Any]])
        let rule = rules.first { $0["domain"] as? [String] == ["domain:private.test"] }
        return rule?["outboundTag"] as? String
    }

    func testRemovedServerCannotFallThroughToDirectOrUseRetainedActiveProfile() throws {
        var settings = AppSettings()
        settings.customRules = [
            RoutingRule(target: .server(other.id), domains: ["private.test"]),
            RoutingRule(target: .direct, domains: ["private.test"])
        ]
        XCTAssertEqual(try outbound(settings, [main, other]), ProfileTags.server(other.id))
        assertRefused(.missingServer, settings, [main])

        settings.customRules[0].target = .server(main.id)
        assertRefused(.missingServer, settings, [other])
        XCTAssertTrue(Builder.buildRunConfig(active: main, allServers: [other], settings: settings,
                                             ports: InboundPorts(), includeTun: true,
                                             controlPort: 0, controlSecret: "").isEmpty)
    }

    func testAbsentGroupAndEmptyManualGroupsAreRejected() {
        var group = ServerGroup(memberIDs: [other.id])
        var settings = groupSettings(group)
        settings.serverGroups = []
        assertRefused(.missingGroup, settings, [main, other])
        assertRefused(.missingGroup, groupSettings(group), [main])
        group.kind = .urltest
        assertRefused(.missingGroup, groupSettings(group), [main])
    }

    func testManualSelectionMustStillBelongToGroupAndLibrary() throws {
        var group = ServerGroup(memberIDs: [main.id, other.id], selectedID: other.id)
        XCTAssertEqual(try outbound(groupSettings(group), [main, other]), ProfileTags.server(other.id))
        assertRefused(.missingSelection, groupSettings(group), [main])
        group.memberIDs = [main.id]
        assertRefused(.missingSelection, groupSettings(group), [main, other])
        group.selectedID = nil
        XCTAssertEqual(try outbound(groupSettings(group), [main]), ProfileTags.server(main.id))
    }

    func testAutomaticAndFastestGroupsRetainTheirOwnSelectionPolicies() throws {
        var group = ServerGroup(kind: .urltest, memberIDs: [other.id, main.id], selectedID: other.id)
        XCTAssertEqual(try outbound(groupSettings(group), [main]), ProfileTags.server(main.id))
        group.query = GroupQuery()
        group.kind = .selector
        XCTAssertEqual(try outbound(groupSettings(group), [main]), ProfileTags.server(main.id))
        group.memberIDs = []
        XCTAssertNil(try outbound(groupSettings(group), [main]))
    }

    func testDisabledAndUnrenderedRulesDoNotBlockConnection() throws {
        var unsupported = RoutingRule(target: .server(other.id), domains: ["ignored.test"])
        unsupported.invert = true
        var settings = AppSettings()
        settings.customRules = [
            RoutingRule(target: .group(UUID()), domains: ["disabled.test"], enabled: false),
            RoutingRule(target: .server(other.id)),
            unsupported,
            RoutingRule(target: .proxy, domains: ["private.test"])
        ]
        XCTAssertEqual(try outbound(settings, [main]), ProfileTags.defaultSelector)
    }

    func testResolverCannotSilentlyIgnoreExplicitServerOrGroup() {
        let group = ServerGroup(memberIDs: [main.id])
        var settings = AppSettings()
        settings.serverGroups = [group]
        for tag in [ProfileTags.server(main.id), ProfileTags.server(other.id), group.tag, ProfileTags.group(UUID())] {
            settings.dns.servers = [
                DNSServerEntry(tag: "test", kind: .https, server: "resolver.test", detour: tag)
            ]
            assertRefused(.unsupportedDNSDetour, settings, [main])
        }
    }

    func testOnlyRenderedResolversRequireValidation() {
        var settings = AppSettings()
        let tag = ProfileTags.server(other.id)
        settings.dns.servers = [
            DNSServerEntry(tag: "system", kind: .local, detour: tag),
            DNSServerEntry(tag: "fake", kind: .fakeip, detour: tag),
            DNSServerEntry(tag: "unfinished", kind: .udp, server: "   ", detour: tag),
            DNSServerEntry(tag: DNSSettings.Builtin.bootstrap, kind: .tls, server: "bootstrap.test", detour: tag)
        ]
        XCTAssertNoThrow(try data(settings, [main]))
        settings.dns.enabled = false
        settings.dns.servers.append(DNSServerEntry(tag: "disabled", server: "resolver.test", detour: tag))
        XCTAssertNoThrow(try data(settings, [main]))
    }
}
#endif
