// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import WarpWire

typealias PosixClient = HTTP2ClientTransport.Posix
typealias PosixServer = HTTP2ServerTransport.Posix

/// Keepalive settings matching deployed peers (10 s ping, 5 s timeout, idle pings allowed).
enum Keepalive {
    static let client = HTTP2ClientTransport.Config.Keepalive(time: .seconds(10), timeout: .seconds(5), allowWithoutCalls: true)
    /// Peers ping us every 10 s even when idle; the server must tolerate it or it would
    /// close their connections for "too many pings".
    static let server = HTTP2ServerTransport.Config.Keepalive(
        time: .seconds(10), timeout: .seconds(5),
        clientBehavior: .init(minPingIntervalWithoutCalls: .seconds(5), allowWithoutCalls: true))
}

func resolvableTarget(_ ip: IPAddress, port: UInt16) -> any ResolvableTarget {
    ip.isV4 ? ResolvableTargets.IPv4.ipv4(address: ip.description, port: Int(port))
            : ResolvableTargets.IPv6.ipv6(address: ip.description, port: Int(port))
}

/// One running gRPC client plus the task driving its connections.
final class ClientHandle<Transport: ClientTransport>: Sendable {
    let client: GRPCClient<Transport>
    private let runner: Task<Void, Never>

    init(transport: Transport) {
        let client = GRPCClient(transport: transport)
        self.client = client
        runner = Task { try? await client.runConnections() }
    }

    func close() {
        client.beginGracefulShutdown()
        runner.cancel()
    }

    deinit { close() }
}

/// Our TLS channel to one peer, trusting only that peer's own certificate.
final class PeerLink: Sendable {
    let address: IPAddress
    let port: UInt16
    /// The certificate this channel trusts: the peer's own, which no other running instance has.
    let certificatePEM: String
    let handle: ClientHandle<PosixClient>
    let warp: WireWarp.Client<PosixClient>

    init(address: IPAddress, port: UInt16, certificatePEM: String) throws {
        let transport = try PosixClient(
            target: resolvableTarget(address, port: port),
            transportSecurity: .tls { tls in
                tls.trustRoots = .certificates([.bytes(Array(certificatePEM.utf8), format: .pem)])
                // The trust store holds exactly the peer's certificate, which already pins
                // the identity; its SANs list the peer's addresses, not necessarily the one
                // discovery handed us.
                tls.serverCertificateVerification = .noHostnameVerification
            },
            config: .defaults { config in
                config.connection.keepalive = Keepalive.client
                config.backoff = .init(initial: .milliseconds(500), max: .seconds(5), multiplier: 1.6, jitter: 0.2)
            },
            serviceConfig: ServiceConfig(methodConfig: [
                MethodConfig(names: [MethodConfig.Name(service: "Warp")], maxResponseMessageBytes: 16 << 20),
            ])
        )
        self.address = address
        self.port = port
        self.certificatePEM = certificatePEM
        handle = ClientHandle(transport: transport)
        warp = WireWarp.Client(wrapping: handle.client)
    }

    func close() { handle.close() }
}

/// Short-lived plaintext client for the registration service.
enum RegistrationCall {
    static func with<R: Sendable>(_ address: IPAddress, port: UInt16,
                                   _ body: @Sendable (WireWarpRegistration.Client<PosixClient>) async throws -> R) async throws -> R {
        let transport = try PosixClient(target: resolvableTarget(address, port: port), transportSecurity: .plaintext)
        let handle = ClientHandle(transport: transport)
        defer { handle.close() }
        return try await body(WireWarpRegistration.Client(wrapping: handle.client))
    }
}

extension CallOptions {
    static func timeout(_ d: Duration) -> CallOptions {
        var o = CallOptions.defaults
        o.timeout = d
        return o
    }
}
