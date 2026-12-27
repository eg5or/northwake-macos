// macOS-only: the iOS tunnel runs inside the NetworkExtension, where probes
// are not routed through the device's own utun.
#if os(macOS)
import Foundation
import SystemConfiguration

/// The network interface traffic leaves through when it is not in the tunnel.
///
/// With TUN up, the default route points at a utun device, and a probe that
/// follows it is answered by the tunnel's own TCP stack on this machine — a
/// "connect" that completes in a millisecond whatever the server's distance.
/// Binding the probe socket to the physical interface keeps it off the tunnel
/// without any route changes, and so without root.
enum PhysicalInterface {

    struct Info: Sendable {
        var name: String
        var index: UInt32
    }

    /// The primary interface macOS reports, unless that is a tunnel.
    ///
    /// The tunnel only installs routes; it does not become the primary
    /// service, so `State:/Network/Global/IPv4` keeps naming Wi-Fi or Ethernet.
    static func current() -> Info? {
        if let name = primaryFromDynamicStore(), let info = info(for: name) {
            return info
        }
        return firstPhysicalWithIPv4()
    }

    private static func primaryFromDynamicStore() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "Northwake" as CFString, nil, nil),
              let values = SCDynamicStoreCopyMultiple(store, primaryKeys as CFArray, nil) as? [String: Any]
        else { return nil }
        return physicalPrimary(in: values)
    }

    static func physicalPrimary(in values: [String: Any]) -> String? {
        for key in primaryKeys {
            guard let primary = values[key] as? [String: Any],
                  let name = primary["PrimaryInterface"] as? String,
                  !name.isEmpty, !isTunnel(name), !name.hasPrefix("lo") else { continue }
            return name
        }
        return nil
    }

    private static func info(for name: String) -> Info? {
        let index = if_nametoindex(name)
        return index == 0 ? nil : Info(name: name, index: index)
    }

    /// Fallback: the first `en*` interface that holds a routable IPv4 address.
    private static func firstPhysicalWithIPv4() -> Info? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en"),
                  let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0 else { continue }
            let isLinkLocal = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                (UInt32(bigEndian: $0.pointee.sin_addr.s_addr) >> 16) == 0xA9FE
            }
            if !isLinkLocal, let info = info(for: name) { return info }
        }
        return nil
    }

    struct DNSConfiguration: Equatable, Sendable {
        var services: [String]
        var resolvers: [String]
    }

    private static let primaryKeys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
    private static let serviceDNSPatterns = ["^(State|Setup):/Network/Service/[^/]+/DNS$"]

    private static let addressPatterns = ["^State:/Network/Interface/[^/]+/IPv[46]$"]

    /// Global DNS can name Northwake's own utun. Read DNS from the primary physical
    /// services, keeping manual and DHCP addresses in preference order.
    static func physicalDNS() -> DNSConfiguration {
        guard let store = SCDynamicStoreCreate(nil, "Northwake" as CFString, nil, nil),
              let values = SCDynamicStoreCopyMultiple(store, primaryKeys as CFArray,
                                                      serviceDNSPatterns as CFArray) as? [String: Any]
        else { return DNSConfiguration(services: [], resolvers: []) }
        return physicalDNS(from: values)
    }

    static func physicalDNS(from values: [String: Any]) -> DNSConfiguration {
        var services: [String] = []
        var resolvers: [String] = []
        for key in primaryKeys {
            guard let primary = values[key] as? [String: Any],
                  let name = primary["PrimaryInterface"] as? String, !isTunnel(name),
                  let id = primary["PrimaryService"] as? String, !services.contains(id)
            else { continue }
            services.append(id)
            for source in ["Setup", "State"] {
                let dns = values["\(source):/Network/Service/\(id)/DNS"] as? [String: Any]
                for address in dns?["ServerAddresses"] as? [String] ?? []
                    where address != "172.19.0.2" && !resolvers.contains(address) {
                    resolvers.append(address)
                }
            }
        }
        return DNSConfiguration(services: services, resolvers: resolvers)
    }

    private final class DNSObserver: Sendable {
        let onChange: @Sendable () -> Void
        init(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    }

    static func observeDNSChanges(_ onChange: @escaping @Sendable () -> Void) -> SCDynamicStore? {
        let observer = DNSObserver(onChange)
        defer { withExtendedLifetime(observer) {} }
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(observer).toOpaque(),
            retain: { info in
                _ = Unmanaged<DNSObserver>.fromOpaque(info).retain()
                return info
            },
            release: { info in Unmanaged<DNSObserver>.fromOpaque(info).release() },
            copyDescription: nil
        )
        guard let store = SCDynamicStoreCreate(nil, "Northwake DNS" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<DNSObserver>.fromOpaque(info).takeUnretainedValue().onChange()
        }, &context),
        SCDynamicStoreSetNotificationKeys(store, primaryKeys as CFArray,
                                          (serviceDNSPatterns + addressPatterns) as CFArray),
        SCDynamicStoreSetDispatchQueue(store, .main) else { return nil }
        return store
    }

    /// The default gateways macOS routes through, IPv4 and IPv6, as the
    /// primary service reports them. Read before the tunnel installs its own
    /// routes, which do not change these keys.
    static func systemGateways() -> [String] {
        guard let store = SCDynamicStoreCreate(nil, "Northwake" as CFString, nil, nil) else { return [] }
        return ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"].compactMap { key in
            guard let value = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  let router = value["Router"] as? String, !router.isEmpty else { return nil }
            return router
        }
    }

    static func isTunnel(_ name: String) -> Bool {
        name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
    }

    struct Snapshot: Equatable, Sendable {
        var device: String?
        var gateways: [String]
        var dns: DNSConfiguration
        // Kept only in memory. An address lease can change while the interface,
        // gateway and DNS stay identical.
        var addresses: [String] = []
    }

    static func addresses(for device: String, in values: [String: Any]) -> [String] {
        guard !isTunnel(device) else { return [] }
        var result = Set<String>()
        for family in ["IPv4", "IPv6"] {
            let key = "State:/Network/Interface/\(device)/\(family)"
            guard let entry = values[key] as? [String: Any],
                  let addresses = entry["Addresses"] as? [String] else { continue }
            for address in addresses {
                let value = address.lowercased()
                guard !value.isEmpty, !value.hasPrefix("169.254."), !value.hasPrefix("fe80:"),
                      value != "0.0.0.0", value != "::" else { continue }
                result.insert(value)
            }
        }
        return result.sorted()
    }

    static func snapshot() -> Snapshot {
        // Read the lease, gateway and resolver state together. Independent
        // lookups during a handoff can combine two different networks.
        guard let store = SCDynamicStoreCreate(nil, "Northwake" as CFString, nil, nil),
              let values = SCDynamicStoreCopyMultiple(store, primaryKeys as CFArray,
                   (serviceDNSPatterns + addressPatterns) as CFArray) as? [String: Any] else {
            return Snapshot(device: current()?.name, gateways: systemGateways(), dns: physicalDNS())
        }
        let device = physicalPrimary(in: values).flatMap { info(for: $0) }?.name ?? firstPhysicalWithIPv4()?.name
        let gateways = primaryKeys.compactMap { key -> String? in
            guard let primary = values[key] as? [String: Any],
                  let name = primary["PrimaryInterface"] as? String, !isTunnel(name),
                  let router = primary["Router"] as? String, !router.isEmpty else { return nil }
            return router
        }
        return Snapshot(device: device, gateways: gateways, dns: physicalDNS(from: values),
                        addresses: device.map { addresses(for: $0, in: values) } ?? [])
    }
}
#endif
