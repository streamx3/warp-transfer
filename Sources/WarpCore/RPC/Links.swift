// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import NIOCore
import NIOPosix
import Synchronization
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

/// Binds a socket to one interface (IP_BOUND_IF / IPV6_BOUND_IF): it then sends and receives
/// through that interface only. Set before the socket binds or connects.
func bindToInterface(_ channel: any Channel, index: UInt32, v4: Bool) -> EventLoopFuture<Void> {
    let option = v4
        ? ChannelOptions.Types.SocketOption(level: SocketOptionLevel(IPPROTO_IP), name: IP_BOUND_IF)
        : ChannelOptions.Types.SocketOption(level: SocketOptionLevel(IPPROTO_IPV6), name: IPV6_BOUND_IF)
    return channel.setOption(option, value: SocketOptionValue(index))
}

extension NetworkInterfaces.Route {
    /// Makes every connection of a client to `destination` leave through this route's interface
    /// (`NetworkInterfaces.route`), ahead of the hook set already (`ClientChannels`).
    func install(in config: inout PosixClient.Config, towards destination: IPAddress) {
        guard case .interface(let index) = self else { return }
        let next = config.channelDebuggingCallbacks.onCreateTCPConnection
        let v4 = destination.isV4
        config.channelDebuggingCallbacks.onCreateTCPConnection = { channel in
            bindToInterface(channel, index: index, v4: v4).flatMap {
                next?(channel) ?? channel.eventLoop.makeSucceededVoidFuture()
            }
        }
    }
}

/// Makes a server's listening socket accept only through one interface, after the hook set
/// already (`ServerConnections`).
func bindListener(in config: inout PosixServer.Config, index: UInt32, v4: Bool) {
    let previous = config.channelDebuggingCallbacks.onBindTCPListener
    config.channelDebuggingCallbacks.onBindTCPListener = { channel in
        (previous?(channel) ?? channel.eventLoop.makeSucceededVoidFuture()).flatMap {
            bindToInterface(channel, index: index, v4: v4)
        }
    }
}

/// The TCP channels of one client, so that its owner can end a connect still pending. Nothing
/// else does: cancelling the client or shutting it down leaves a connect running, and the
/// transport keeps NIO's fixed 10 s connect timeout, so a dial to an address that never answers
/// would hold `ClientHandle.shutdown` for 10 s.
final class ClientChannels: Sendable {
    private struct State {
        var open: [ObjectIdentifier: any Channel] = [:]
        var closed = false
    }

    private let state = Mutex(State())

    /// Sets the transport's hook, which gets each channel before it connects.
    func install(in config: inout PosixClient.Config) {
        config.channelDebuggingCallbacks.onCreateTCPConnection = { [self] in track($0) }
    }

    private func track(_ channel: any Channel) -> EventLoopFuture<Void> {
        let key = ObjectIdentifier(channel)
        let added = state.withLock { state in
            guard !state.closed else { return false }
            state.open[key] = channel
            return true
        }
        // A reconnect after `closeAll` never dials.
        guard added else { return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
        channel.closeFuture.whenComplete { [self] _ in
            state.withLock { _ = $0.open.removeValue(forKey: key) }
        }
        return channel.eventLoop.makeSucceededVoidFuture()
    }

    /// Closes the channels still connecting. No call has gone out on them.
    func closeConnecting() {
        for channel in state.withLock({ Array($0.open.values) }) where !channel.isActive {
            channel.close(promise: nil)
        }
    }

    /// Closes every channel, and any made later.
    func closeAll() {
        for channel in closeForGood() { channel.close(promise: nil) }
    }

    /// `closeAll`, for an abort: each connection is cut at the socket rather than closed over TLS
    /// (`Channel.closeNow`). Returns the channels being closed, for a caller that waits for them.
    func closeAllNow() -> [any Channel] {
        let all = closeForGood()
        for channel in all { channel.closeNow() }
        return all
    }

    private func closeForGood() -> [any Channel] {
        state.withLock { state in
            state.closed = true
            return Array(state.open.values)
        }
    }
}

/// One running gRPC client plus the task driving its connections.
final class ClientHandle<Transport: ClientTransport>: Sendable {
    let client: GRPCClient<Transport>
    private let runner: Task<Void, Never>
    private let channels: ClientChannels?

    /// `channels`: the transport's, when it was made with `ClientChannels.install`. Only
    /// `shutdown` uses it.
    init(transport: Transport, channels: ClientChannels? = nil) {
        let client = GRPCClient(transport: transport)
        self.client = client
        self.channels = channels
        runner = Task { try? await client.runConnections() }
    }

    func close() {
        client.beginGracefulShutdown()
        runner.cancel()
    }

    /// Like `close`, but returns only once the connections have stopped: calls in flight get
    /// `grace` to finish, then they are cut. For a caller that owns the event loop group and must
    /// shut it down afterwards (`DirectNote`). With `channels`, a connect still pending ends at
    /// once, and the whole shutdown within about `grace`.
    func shutdown(grace: Duration = .seconds(1)) async {
        client.beginGracefulShutdown()
        channels?.closeConnecting()
        let runner = runner
        let channels = channels
        let cutoff = Task {
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            DirectTrace.note("shutdown: grace over, cutting the connections")
            runner.cancel()
            channels?.closeAll()
        }
        await runner.value
        cutoff.cancel()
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

    /// `channels`: for a link that will be ended with `shutdown` (`DirectNote`), or whose
    /// connections an abort must be able to close (`Termination.clients`). `ownsChannels` false
    /// for channels shared with other clients (the session's): `shutdown` then leaves them alone,
    /// as closing them for good at its cutoff would end every other client's too.
    ///
    /// `scope`: the networks it may leave through (`NetworkInterfaces.route`); throws
    /// `OutsideNetworkScope` for an address outside them, before anything is sent.
    init(address: IPAddress, port: UInt16, certificatePEM: String, scope: NetworkScope = .local,
         eventLoopGroup: any EventLoopGroup = .singletonMultiThreadedEventLoopGroup,
         channels: ClientChannels? = nil, ownsChannels: Bool = true) throws {
        let route = try NetworkInterfaces.route(to: address, scope: scope)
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
                channels?.install(in: &config)
                route.install(in: &config, towards: address)
            },
            serviceConfig: ServiceConfig(methodConfig: [
                MethodConfig(names: [MethodConfig.Name(service: "Warp")], maxResponseMessageBytes: 16 << 20),
            ]),
            eventLoopGroup: eventLoopGroup
        )
        self.address = address
        self.port = port
        self.certificatePEM = certificatePEM
        handle = ClientHandle(transport: transport, channels: ownsChannels ? channels : nil)
        warp = WireWarp.Client(wrapping: handle.client)
    }

    func close() { handle.close() }

    /// Closes the channel and waits until it has stopped.
    func shutdown(grace: Duration = .seconds(1)) async { await handle.shutdown(grace: grace) }

    /// Returns once the channel has completed its TLS handshake and the peer answered a Ping,
    /// which only the holder of the certificate's key can do. Deployed peers answer Ping from
    /// anyone; one that does not implement it has still answered.
    func prove(as caller: WireCaller, timeout: Duration) async throws {
        do {
            _ = try await warp.ping(caller, options: .timeout(timeout))
        } catch let e as RPCError where e.code == .unimplemented {
            // It answered: the channel is up.
        }
    }
}

/// Short-lived plaintext client for the registration service.
enum RegistrationCall {
    /// `channels`: where the client's TCP channels are kept, so that a session's `abortNow` can
    /// close them (`Termination.clients`). `scope`: as `PeerLink`'s.
    static func with<R: Sendable>(_ address: IPAddress, port: UInt16, scope: NetworkScope = .local,
                                   channels: ClientChannels? = nil,
                                   _ body: @Sendable (WireWarpRegistration.Client<PosixClient>) async throws -> R) async throws -> R {
        let route = try NetworkInterfaces.route(to: address, scope: scope)
        let transport = try PosixClient(target: resolvableTarget(address, port: port), transportSecurity: .plaintext,
                                        config: .defaults {
                                            channels?.install(in: &$0)
                                            route.install(in: &$0, towards: address)
                                        })
        let handle = ClientHandle(transport: transport)
        defer { handle.close() }
        return try await body(WireWarpRegistration.Client(wrapping: handle.client))
    }

    /// Like `with`, on `group`, and it returns only once the client has stopped, so the caller
    /// may then shut `group` down.
    static func once<R: Sendable>(_ address: IPAddress, port: UInt16, scope: NetworkScope = .local,
                                  on group: any EventLoopGroup, grace: Duration = .seconds(1),
                                  _ body: @Sendable (WireWarpRegistration.Client<PosixClient>) async throws -> R) async throws -> R {
        let route = try NetworkInterfaces.route(to: address, scope: scope)
        let channels = ClientChannels()
        let transport = try PosixClient(target: resolvableTarget(address, port: port), transportSecurity: .plaintext,
                                        config: .defaults {
                                            channels.install(in: &$0)
                                            route.install(in: &$0, towards: address)
                                        }, eventLoopGroup: group)
        let handle = ClientHandle(transport: transport, channels: channels)
        let result: Result<R, any Error>
        do {
            result = .success(try await body(WireWarpRegistration.Client(wrapping: handle.client)))
        } catch {
            result = .failure(error)
        }
        await handle.shutdown(grace: grace)
        return try result.get()
    }
}

extension CallOptions {
    static func timeout(_ d: Duration) -> CallOptions {
        var o = CallOptions.defaults
        o.timeout = d
        return o
    }
}
