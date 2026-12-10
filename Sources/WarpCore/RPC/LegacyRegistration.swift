// SPDX-License-Identifier: MPL-2.0

import Foundation

/// API v1 certificate exchange: a UDP datagram "REQUEST" to the peer's service port, answered
/// with the sealed certificate as text. Only peers that advertise no api-version use it.
enum LegacyRegistration {
    static let request = Array("REQUEST".utf8)

    static func request(_ address: IPAddress, port: UInt16, scope: NetworkScope = .local,
                        timeout: TimeInterval = 5) async throws -> String {
        let route = try NetworkInterfaces.route(to: address, scope: scope)
        return try await Task.detached {
            try exchange(address, port: port, route: route, timeout: timeout)
        }.value
    }

    private static func exchange(_ address: IPAddress, port: UInt16, route: NetworkInterfaces.Route,
                                 timeout: TimeInterval) throws -> String {
        let family = address.isV4 ? AF_INET : AF_INET6
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw CertificateFetchError.legacyTimeout }
        defer { close(fd) }
        // Out through an allowed interface only (`NetworkInterfaces.route`).
        if case .interface(var index) = route {
            let ok = address.isV4
                ? setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
                : setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
            guard ok == 0 else { throw OutsideNetworkScope(address: address) }
        }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var storage = sockaddr_storage()
        let length: socklen_t
        if address.isV4 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: address.bytes) }
            withUnsafeMutableBytes(of: &storage) { dst in withUnsafeBytes(of: &sin) { dst.copyBytes(from: $0) } }
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
        } else {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: address.bytes) }
            withUnsafeMutableBytes(of: &storage) { dst in withUnsafeBytes(of: &sin6) { dst.copyBytes(from: $0) } }
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        }
        let sent = withUnsafePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(fd, request, request.count, 0, sa, length)
            }
        }
        guard sent == request.count else { throw CertificateFetchError.legacyTimeout }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let n = recv(fd, &buffer, buffer.count, 0)
        guard n > 0 else { throw CertificateFetchError.legacyTimeout }
        return String(decoding: buffer[0..<n], as: UTF8.self)
    }
}
