// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import NIOCore
import Synchronization
import WarpWire

/// The TCP connections one of our servers accepted, and the StartTransfer streams on them. A send
/// learns from its stream when the receiver has everything (`Delivery`); a stopping server closes
/// the connections to end what is left, since cancelling its task only stops them reading.
final class ServerConnections: Sendable {
    private struct Key: Hashable {
        let ident: String
        let opKey: UInt64
    }

    private struct State {
        var connections: [ObjectIdentifier: any Channel] = [:]
        /// Oldest first: a peer may ask for one op on more than one stream.
        var streams: [Key: [Delivery]] = [:]
        var closed = false
    }

    private let state = Mutex(State())

    /// Sets the transport's hooks, which get each accepted connection and stream.
    func install(in config: inout PosixServer.Config) {
        config.channelDebuggingCallbacks.onAcceptTCPConnection = { [self] in accepted($0) }
        config.channelDebuggingCallbacks.onAcceptHTTP2Stream = { [self] in opened($0) }
    }

    private func accepted(_ channel: any Channel) -> EventLoopFuture<Void> {
        let key = ObjectIdentifier(channel)
        let added = state.withLock { state in
            guard !state.closed else { return false }
            state.connections[key] = channel
            return true
        }
        // A connection accepted after `closeAll` is refused.
        guard added else { return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
        channel.closeFuture.whenComplete { [self] _ in
            state.withLock { _ = $0.connections.removeValue(forKey: key) }
        }
        return channel.eventLoop.makeSucceededVoidFuture()
    }

    private func opened(_ stream: any Channel) -> EventLoopFuture<Void> {
        stream.eventLoop.makeCompletedFuture {
            let delivery = Delivery(stream: stream)
            let pipeline = stream.pipeline.syncOperations
            try pipeline.addHandler(EndWatch(delivery), position: .first)
            try pipeline.addHandler(RequestWatch(owner: self, delivery: delivery), position: .last)
        }
    }

    fileprivate func register(_ delivery: Delivery, ident: String, opKey: UInt64) {
        let key = Key(ident: ident, opKey: opKey)
        state.withLock { $0.streams[key, default: []].append(delivery) }
        delivery.stream.closeFuture.whenComplete { [self] _ in
            state.withLock { state in
                state.streams[key]?.removeAll { $0 === delivery }
                if state.streams[key]?.isEmpty == true { state.streams[key] = nil }
            }
        }
    }

    /// The stream carrying StartTransfer for `opKey` from `ident`, taken out of the registry. A
    /// peer that asks twice for one op has its oldest open stream served: replacing it with the
    /// newer one let the first handler follow a stream that soon ends on an error, and call
    /// the transfer delivered while its own data still waited.
    func take(ident: String, opKey: UInt64) -> Delivery? {
        state.withLock { state in
            let key = Key(ident: ident, opKey: opKey)
            guard var waiting = state.streams[key], !waiting.isEmpty else { return nil }
            let oldest = waiting.removeFirst()
            state.streams[key] = waiting.isEmpty ? nil : waiting
            return oldest
        }
    }

    /// Closes every connection, and refuses any accepted later.
    func closeAll() {
        let all = state.withLock { state in
            state.closed = true
            state.streams = [:]
            return Array(state.connections.values)
        }
        for channel in all { channel.close(promise: nil) }
    }
}

/// One StartTransfer stream on our server. Its handler returns once every piece is handed to
/// gRPC, while most of the file can still wait behind HTTP/2 flow control and in socket buffers;
/// `wait` tells when the receiver has it all, as far as this side can see: its TCP stack has
/// acknowledged every byte. Its app may not have read them yet (`WarpSession.deliverySettle`).
final class Delivery: Sendable {
    enum Outcome: Sendable, Equatable {
        /// The trailers went out and the receiver's TCP stack acknowledged every byte on the
        /// connection.
        case delivered
        /// The stream was reset before its trailers went out.
        case cut
        /// The connection closed before the receiver acknowledged everything.
        case connectionLost
        /// The receiver took nothing for `stallLimit`.
        case stalled
        /// The wait was cancelled; the stream was reset if it was still open.
        case stopped
    }

    let stream: any Channel
    private let connection: (any Channel)?
    /// Set from the stream's pipeline: whether it raised an error, and whether it has ended.
    private let end = Mutex((errored: false, ended: false))
    private let backPressureHidden = Mutex(false)

    init(stream: any Channel) {
        self.stream = stream
        connection = stream.parent
    }

    /// Tests: the stream's handlers no longer hear that it stopped taking writes (`EndWatch`), so
    /// that its send writes everything at once however slow the receiver, as a sender does whose
    /// writes outrun the event loop. Set before the first write.
    func hideBackPressure() { backPressureHidden.withLock { $0 = true } }
    fileprivate var hidesBackPressure: Bool { backPressureHidden.withLock { $0 } }

    /// How often `wait` looks, and how far the connection must move to count as progress: more
    /// than keepalive pings and their acks, less than one HTTP/2 data frame.
    static let pollInterval = Duration.milliseconds(25)
    static let progressStep: UInt64 = 16 << 10

    /// Waits until the stream has ended by sending its trailers (both sides have then ended it),
    /// then until the connection's receiver has acknowledged every byte written to it. Bytes
    /// queued for other streams on the connection count too: they cannot be told apart. Fails
    /// once the connection has made no progress for `stallLimit`. Cancelling resets the stream.
    func wait(stallLimit: Duration) async -> Outcome {
        let clock = ContinuousClock()
        var mark = await Self.bytesSent(on: connection) ?? 0
        var moved = clock.now
        var sampled = clock.now
        while true {
            do {
                // Also first: the flush that follows the trailers is coalesced for up to 100 µs.
                try await Task.sleep(for: Self.pollInterval)
            } catch {
                stream.close(promise: nil)
                return .stopped
            }
            let ended = end.withLock { $0 }
            if ended.ended {
                if ended.errored { return .cut }
                // The stream also ends cleanly when its connection closes.
                guard let connection, connection.isActive,
                      let left = await Self.unacknowledged(on: connection) else { return .connectionLost }
                if left == 0 { return .delivered }
            }
            if clock.now - sampled >= .seconds(1) {
                sampled = clock.now
                if let sent = await Self.bytesSent(on: connection), sent >= mark + Self.progressStep {
                    mark = sent
                    moved = clock.now
                } else if clock.now - moved >= stallLimit {
                    stream.close(promise: nil)
                    return .stalled
                }
            }
        }
    }

    fileprivate func sawError() { end.withLock { $0.errored = true } }
    fileprivate func sawEnd() { end.withLock { $0.ended = true } }

    /// Bytes the connection has put on the wire, retransmissions aside: they grow only while the
    /// receiver opens its window. Darwin only; elsewhere nil, and `stallLimit` then bounds the
    /// whole wait.
    private static func bytesSent(on connection: (any Channel)?) async -> UInt64? {
        #if canImport(Darwin)
        guard let provider = connection as? any SocketOptionProvider,
              let info = try? await provider.getTCPConnectionInfo().get() else { return nil }
        return info.tcpi_txbytes &- info.tcpi_txretransmitbytes
        #else
        return nil
        #endif
    }

    /// Bytes written to the connection that the receiver has not acknowledged: what NIO still
    /// holds, plus on Darwin the socket's send buffer, which counts bytes in flight. Elsewhere the
    /// kernel's share is not seen, so this can read zero while the last bytes are still on their
    /// way. Nil once the connection is closed.
    private static func unacknowledged(on connection: any Channel) async -> Int? {
        guard let buffered = try? await connection.getOption(.bufferedWritableBytes).get() else { return nil }
        #if canImport(Darwin)
        guard let provider = connection as? any SocketOptionProvider,
              let info = try? await provider.getTCPConnectionInfo().get() else { return nil }
        return buffered + Int(info.tcpi_snd_sbbytes)
        #else
        return buffered
        #endif
    }
}

/// First in a stream's pipeline, so that it sees what the stream itself raises: an error before
/// it ends means a reset (sent or received), not both sides finishing.
private final class EndWatch: ChannelInboundHandler {
    typealias InboundIn = NIOAny
    private let delivery: Delivery

    init(_ delivery: Delivery) { self.delivery = delivery }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        delivery.sawError()
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        delivery.sawEnd()
        context.fireChannelInactive()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        guard !delivery.hidesBackPressure else { return }
        context.fireChannelWritabilityChanged()
    }
}

/// Last in a stream's pipeline, after gRPC has decoded the request: registers a StartTransfer
/// stream under the op it asks for, before its handler can run. That relies on the transport
/// adding it after NIOAsyncChannelHandler, which forwards each read before its consumer gets it.
private final class RequestWatch: ChannelInboundHandler {
    typealias InboundIn = RPCRequestPart<GRPCNIOTransportBytes>
    private static let path = "/" + WireWarp.Method.StartTransfer.descriptor.fullyQualifiedMethod
    private let owner: ServerConnections
    private let delivery: Delivery
    private var isStartTransfer = false

    init(owner: ServerConnections, delivery: Delivery) {
        self.owner = owner
        self.delivery = delivery
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .metadata(let metadata):
            isStartTransfer = metadata[stringValues: ":path"].contains(Self.path)
        case .message(let bytes):
            // StartTransfer has one request message.
            if isStartTransfer, let ref = try? ProtobufDeserializer<WireOpRef>().deserialize(bytes) {
                owner.register(delivery, ident: ref.ident, opKey: ref.opKey)
            }
            isStartTransfer = false
        }
        // Nothing after this uses it today; forwarded so that a handler added later still would.
        context.fireChannelRead(data)
    }
}
