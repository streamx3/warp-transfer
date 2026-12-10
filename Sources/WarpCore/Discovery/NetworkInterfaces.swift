// SPDX-License-Identifier: MPL-2.0

import Foundation

/// One address on one local interface.
public struct LocalAddress: Sendable, Hashable {
    public let interface: String
    public let address: IPAddress
    public let prefixLength: Int
    /// The interface's index (`if_nametoindex`), for binding a socket or a DNS-SD operation to
    /// it; 0 when not known (an address override).
    public let index: UInt32

    init(interface: String, address: IPAddress, prefixLength: Int, index: UInt32 = 0) {
        self.interface = interface
        self.address = address
        self.prefixLength = prefixLength
        self.index = index
    }
}

/// Which kinds of network the session may use: it listens, announces, browses and dials only on
/// interfaces of these kinds ("dark forest": nothing outside, so that nobody there learns the
/// device is there). The default is `.local`.
public struct NetworkScope: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Wi-Fi, wired and USB Ethernet, and bridges to local devices (Personal Hotspot clients, a
    /// Thunderbolt bridge, virtual machines).
    public static let local = NetworkScope(rawValue: 1 << 0)
    /// VPN and other tunnels.
    public static let vpn = NetworkScope(rawValue: 1 << 1)
    /// The cellular data interface.
    public static let carrier = NetworkScope(rawValue: 1 << 2)

    /// The local network, plus VPN and carrier networks where the user allowed them.
    public init(allowsVPN: Bool, allowsCarrier: Bool) {
        self = .local
        if allowsVPN { insert(.vpn) }
        if allowsCarrier { insert(.carrier) }
    }
}

/// What kind of network an interface is on, from its name.
public enum InterfaceClass: Sendable, Equatable {
    case local, vpn, carrier
    /// Never used: loopback, AWDL and its low-latency companion, the iPhone/Mac USB link
    /// (`anpi`), the Wi-Fi soft AP's own interface, 6in4/6to4 tunnels, and anything unknown.
    case never

    /// Classifies by the interface's BSD name without its unit number (`en0` → `en`). Unknown
    /// kinds are `never`, so a new kind of interface stays dark until someone classifies it.
    public static func of(_ name: String) -> InterfaceClass {
        let kind = String(name.prefix { !$0.isNumber })
        switch kind {
        case "en", "bridge": return .local
        case "utun", "ipsec", "ppp", "tun", "tap", "wg", "zt", "feth", "gpd": return .vpn
        case "pdp_ip": return .carrier
        default: return .never
        }
    }

    /// Whether `scope` allows this kind of interface.
    public func isAllowed(in scope: NetworkScope) -> Bool {
        switch self {
        case .local: scope.contains(.local)
        case .vpn: scope.contains(.vpn)
        case .carrier: scope.contains(.carrier)
        case .never: false
        }
    }
}

/// Why a dial was refused (`NetworkInterfaces.route`).
struct OutsideNetworkScope: Error, LocalizedError {
    let address: IPAddress
    var errorDescription: String? {
        "\(address) is not on a network this device is allowed to use (Settings ▸ Experimental)."
    }
}

public enum NetworkInterfaces {
    /// Addresses a peer could dial on the interfaces `scope` allows: up, running, not loopback,
    /// not link-local, and on a local interface not a global IPv6 one (`isListenable`).
    public static func usableAddresses(scope: NetworkScope = .local) -> [LocalAddress] {
        select(allAddresses(), scope: scope).filter(isListenable)
    }

    /// Whether the session may listen on (and so name) `local`: on a local interface only IPv4 and
    /// unique local IPv6 (fc00::/7). A global or temporary IPv6 address there is reachable from the
    /// internet wherever the router does not filter inbound IPv6, and the temporary one is the
    /// source of every connection the device makes, so whoever it talks to learns it. Upstream
    /// peers dial IPv4. On VPN and carrier interfaces, which the user allowed knowing that, every
    /// address.
    static func isListenable(_ local: LocalAddress) -> Bool {
        guard InterfaceClass.of(local.interface) == .local else { return true }
        return local.address.isV4 || local.address.bytes[0] & 0xFE == 0xFC
    }

    /// Whether a socket can be bound to `address` (port 0) now, through interface `index` unless 0.
    /// Not for an address that is gone, or not usable yet or any more: an IPv6 address still
    /// checked for duplicates or left from an old prefix (the kernel says EADDRNOTAVAIL).
    static func canBind(_ address: IPAddress, index: UInt32) -> Bool {
        let fd = socket(address.isV4 ? AF_INET : AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if index != 0 {
            var value = Int32(bitPattern: index)
            let set = address.isV4
                ? setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &value, socklen_t(MemoryLayout<Int32>.size))
                : setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &value, socklen_t(MemoryLayout<Int32>.size))
            guard set == 0 else { return false }
        }
        func bound<T>(_ sa: inout T) -> Bool {
            withUnsafePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<T>.size)) }
            } == 0
        }
        if address.isV4 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: address.bytes) }
            return bound(&sin)
        } else {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: address.bytes) }
            return bound(&sin6)
        }
    }

    /// The addresses of `all` on interfaces `scope` allows, in a stable order: IPv4 before IPv6,
    /// then by interface name (en0 first on most Macs).
    static func select(_ all: [LocalAddress], scope: NetworkScope) -> [LocalAddress] {
        all.filter { InterfaceClass.of($0.interface).isAllowed(in: scope) }.sorted {
            if $0.address.isV4 != $1.address.isV4 { return $0.address.isV4 }
            if $0.interface != $1.interface { return $0.interface < $1.interface }
            return $0.address.description < $1.address.description
        }
    }

    /// Every address on an interface that is up and running, but for loopback and link-local
    /// ones, whatever kind of interface it is on.
    static func allAddresses() -> [LocalAddress] {
        var result: [LocalAddress] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let sa = entry.ifa_addr else { continue }
            let name = String(cString: entry.ifa_name)
            let family = Int32(sa.pointee.sa_family)
            var bytes: [UInt8] = []
            var prefix = 0
            if family == AF_INET {
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var a = sin.pointee.sin_addr
                    bytes = withUnsafeBytes(of: &a) { Array($0) }
                }
                if let mask = entry.ifa_netmask {
                    mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { m in
                        prefix = UInt32(bigEndian: m.pointee.sin_addr.s_addr).nonzeroBitCount
                    }
                }
            } else if family == AF_INET6 {
                sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    var a = sin6.pointee.sin6_addr
                    bytes = withUnsafeBytes(of: &a) { Array($0) }
                }
                if let mask = entry.ifa_netmask {
                    mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { m in
                        var a = m.pointee.sin6_addr
                        prefix = withUnsafeBytes(of: &a) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
                    }
                }
            } else {
                continue
            }
            guard let ip = IPAddress(bytes: bytes), !ip.isLinkLocal, !ip.isLoopback else { continue }
            result.append(LocalAddress(interface: name, address: ip, prefixLength: prefix,
                                       index: if_nametoindex(entry.ifa_name)))
        }
        return result
    }

    /// The address to tell a peer to use for us: the local IPv4 sharing a subnet with the
    /// peer if there is one, else the first IPv4, else the first IPv6.
    public static func bestLocalAddress(towards peer: IPAddress?, among addresses: [LocalAddress]) -> IPAddress? {
        if let peer {
            if let same = addresses.first(where: { sameSubnet($0.address, peer, prefix: $0.prefixLength) }) {
                return same.address
            }
        }
        return addresses.first(where: { $0.address.isV4 })?.address ?? addresses.first?.address
    }

    static func sameSubnet(_ a: IPAddress, _ b: IPAddress, prefix: Int) -> Bool {
        guard a.isV4 == b.isV4, prefix > 0 else { return false }
        var remaining = prefix
        for (x, y) in zip(a.bytes, b.bytes) {
            if remaining <= 0 { break }
            let bits = min(8, remaining)
            let mask: UInt8 = bits == 8 ? 0xFF : ~(0xFF >> UInt8(bits))
            if x & mask != y & mask { return false }
            remaining -= bits
        }
        return true
    }

    // MARK: Dialing

    /// How an outgoing connection must leave this device.
    enum Route: Equatable {
        /// Not bound: a loopback destination, which never leaves the device (tests dial it).
        case unbound
        /// Bound to this interface index (IP_BOUND_IF / IPV6_BOUND_IF), so that the kernel cannot
        /// send it out of any other interface, even if the routes change while it connects.
        case interface(UInt32)
    }

    /// The dialing rule (no dialing outside the networks `scope` allows):
    /// 1. A loopback destination is dialed unbound: it never leaves the device.
    /// 2. A destination on the subnet of an allowed interface goes out through that interface.
    /// 3. Otherwise it goes out through the interface the system would route it through (the one
    ///    holding `routedSource`, the source address the kernel picks for it), if `scope` allows
    ///    that interface: a LAN subnet behind the Wi-Fi router, say, or a VPN peer with VPN on.
    /// 4. Otherwise the dial is refused. The cost: while a full-tunnel VPN is up and VPN is not
    ///    allowed, a LAN subnet that is reached only through a router (not on-link) is refused
    ///    too, as the system would send it into the tunnel.
    static func route(to destination: IPAddress, scope: NetworkScope, among all: [LocalAddress],
                      routedSource: IPAddress?) throws -> Route {
        if destination.isLoopback { return .unbound }
        let allowed = select(all, scope: scope)
        if let onLink = allowed.first(where: { $0.index != 0 && sameSubnet($0.address, destination, prefix: $0.prefixLength) }) {
            return .interface(onLink.index)
        }
        if let routedSource, let via = allowed.first(where: { $0.address == routedSource && $0.index != 0 }) {
            return .interface(via.index)
        }
        throw OutsideNetworkScope(address: destination)
    }

    /// `route(to:scope:among:routedSource:)` with this device's interfaces and routes now.
    static func route(to destination: IPAddress, scope: NetworkScope) throws -> Route {
        if destination.isLoopback { return .unbound }
        return try route(to: destination, scope: scope, among: allAddresses(),
                         routedSource: routedSource(to: destination))
    }

    /// The source address the kernel would pick for `destination`: connects a UDP socket to it,
    /// which sends nothing, and reads the address it was given.
    static func routedSource(to destination: IPAddress) -> IPAddress? {
        let fd = socket(destination.isV4 ? AF_INET : AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if destination.isV4 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = UInt16(9).bigEndian
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: destination.bytes) }
            var out = sockaddr_in()
            guard connectAndName(fd, &sin, &out) else { return nil }
            return IPAddress(bytes: withUnsafeBytes(of: &out.sin_addr) { Array($0) })
        } else {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = UInt16(9).bigEndian
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: destination.bytes) }
            var out = sockaddr_in6()
            guard connectAndName(fd, &sin6, &out) else { return nil }
            return IPAddress(bytes: withUnsafeBytes(of: &out.sin6_addr) { Array($0) })
        }
    }

    private static func connectAndName<T>(_ fd: Int32, _ to: inout T, _ out: inout T) -> Bool {
        let size = socklen_t(MemoryLayout<T>.size)
        let connected = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard connected == 0 else { return false }
        var length = size
        return withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        } == 0
    }
}
