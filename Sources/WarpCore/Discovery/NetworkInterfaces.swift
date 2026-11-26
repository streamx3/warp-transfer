// SPDX-License-Identifier: MPL-2.0

import Foundation

/// One address on one local interface.
public struct LocalAddress: Sendable, Hashable {
    public let interface: String
    public let address: IPAddress
    public let prefixLength: Int
}

public enum NetworkInterfaces {
    /// Addresses a peer could dial: up, running, not loopback, not link-local, and not on
    /// tunnel-style interfaces (utun, ipsec, awdl, llw), which no LAN peer can reach.
    public static func usableAddresses() -> [LocalAddress] {
        var result: [LocalAddress] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        let skippedPrefixes = ["utun", "ipsec", "awdl", "llw", "lo", "gif", "stf", "anpi", "ap"]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let sa = entry.ifa_addr else { continue }
            let name = String(cString: entry.ifa_name)
            if skippedPrefixes.contains(where: { name.hasPrefix($0) }) { continue }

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
            result.append(LocalAddress(interface: name, address: ip, prefixLength: prefix))
        }
        // Stable order: IPv4 before IPv6, then by interface name (en0 first on most Macs).
        return result.sorted {
            if $0.address.isV4 != $1.address.isV4 { return $0.address.isV4 }
            if $0.interface != $1.interface { return $0.interface < $1.interface }
            return $0.address.description < $1.address.description
        }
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
}
