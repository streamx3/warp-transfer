// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import NIOCore
import NIOHTTP2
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
        /// The listening sockets, from when each is made until it closes: one per address bound
        /// (`WarpSession.startServers`), all sharing this.
        var listeners: [ObjectIdentifier: any Channel] = [:]
        var connections: [ObjectIdentifier: any Channel] = [:]
        /// Connections accepted since the server started, for tests.
        var accepted = 0
        /// One per connection: its held streams share it (`ConnectionPinger`).
        var pingers: [ObjectIdentifier: ConnectionPinger] = [:]
        /// Oldest first: a peer may ask for one op on more than one stream.
        var streams: [Key: [Delivery]] = [:]
        var closed = false
    }

    private let state = Mutex(State())

    /// The limit our TLS server puts on control frames from a client (PING, SETTINGS and a few
    /// rarer ones, acknowledgements included); past it the client's connection ends with
    /// ENHANCE_YOUR_CALM, and every transfer on it fails. gRPC Swift's default is 200 in 10 s.
    /// The acknowledgements of our own pings count (`ConnectionPinger`, at most 48 in 10 s), and
    /// so do upstream's keepalive pings (one per 10 s), its BDP pings while data flows to it,
    /// and its SETTINGS: twice the default leaves room for a receiver whose BDP probing runs
    /// hot during a large transfer beside held ones. The port asks for no client certificate,
    /// so any host on the network can reach it: the limit stays, as each frame costs this side
    /// a small reply at most, and 40 a second is no work to speak of.
    static let controlFrameLimit = RateLimit(maxCount: 400, window: .seconds(10))

    /// Sets the transport's hooks, which get the listening socket, and each accepted connection
    /// and stream.
    func install(in config: inout PosixServer.Config) {
        config.channelDebuggingCallbacks.onBindTCPListener = { [self] in listening($0) }
        config.channelDebuggingCallbacks.onAcceptTCPConnection = { [self] in accepted($0) }
        config.channelDebuggingCallbacks.onAcceptHTTP2Stream = { [self] in opened($0) }
    }

    /// Called before the socket is bound. Refused once `closeEverything` has run, which fails the
    /// bind: a server aborted while it was starting never listens.
    private func listening(_ channel: any Channel) -> EventLoopFuture<Void> {
        let key = ObjectIdentifier(channel)
        let added = state.withLock { state in
            guard !state.closed else { return false }
            state.listeners[key] = channel
            return true
        }
        guard added else { return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
        channel.closeFuture.whenComplete { [self] _ in
            state.withLock { _ = $0.listeners.removeValue(forKey: key) }
        }
        return channel.eventLoop.makeSucceededVoidFuture()
    }

    private func accepted(_ channel: any Channel) -> EventLoopFuture<Void> {
        let key = ObjectIdentifier(channel)
        let pinger = ConnectionPinger(connection: channel)
        let added = state.withLock { state in
            guard !state.closed else { return false }
            state.connections[key] = channel
            state.pingers[key] = pinger
            state.accepted += 1
            return true
        }
        // A connection accepted after `closeAll` is refused.
        guard added else { return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
        channel.closeFuture.whenComplete { [self] _ in
            pinger.close()
            state.withLock { state in
                state.connections[key] = nil
                state.pingers[key] = nil
            }
        }
        return channel.eventLoop.makeSucceededVoidFuture()
    }

    private func opened(_ stream: any Channel) -> EventLoopFuture<Void> {
        let pinger = stream.parent.flatMap { connection in
            state.withLock { $0.pingers[ObjectIdentifier(connection)] }
        }
        return stream.eventLoop.makeCompletedFuture {
            let delivery = Delivery(stream: stream, pinger: pinger)
            let pipeline = stream.pipeline.syncOperations
            try pipeline.addHandler(StreamWatch(delivery), position: .first)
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

    /// `closeAll`, and the listening socket too, at once; a socket bound later is refused
    /// (`listening`). Each connection is cut at the socket, not closed over TLS, which would wait
    /// for the peer (`Channel.closeNow`). Returns every channel being closed, so that the caller
    /// can wait until the port is free and the connections are gone (`Termination`). A graceful
    /// shutdown closes the listener too, but lets the streams it serves run on; this does not.
    func closeEverything() -> [any Channel] {
        let (listeners, connections) = state.withLock { state in
            state.closed = true
            state.streams = [:]
            return (Array(state.listeners.values), Array(state.connections.values))
        }
        for listener in listeners { listener.close(promise: nil) }
        for channel in connections { channel.closeNow() }
        return listeners + connections
    }

    /// Tests: the pings sent so far on the connections open now, summed.
    var pingsSent: Int { state.withLock { $0.pingers.values.reduce(0) { $0 + $1.sent } } }

    /// Tests: the connections accepted since the server started.
    var acceptedCount: Int { state.withLock { $0.accepted } }

    /// Tests: a listening socket, while one is open.
    var listenerForTest: (any Channel)? { state.withLock { $0.listeners.values.first } }
}

/// The PINGs that make a grpc-core receiver write the window updates a held send waits for
/// (`Delivery.holdTrailers`): one sequence per connection, however many of its streams hold.
///
/// Every ping is acknowledged, and our server counts the acknowledgements against its limit on
/// control frames from a client (`ServerConnections.controlFrameLimit`), together with the
/// receiver's own pings and SETTINGS. Past the limit it ends the connection, which fails every
/// transfer on it, and upstream deletes their partial items. Upstream runs several receives at
/// once on its one channel to us, so pings per stream would add up: eight held sends pinging
/// every 50 ms would pass even our raised limit within three seconds.
///
/// A ping goes out every `interval` while any stream of the connection holds and the connection
/// has budget for it: `burst` pings to begin with, one more every `refill`, never more than
/// `burst` saved up. That is at most `burst` + 10 s / `refill`, 48, in any 10 s, however holds
/// come and go: about a quarter of gRPC Swift's default limit, an eighth of ours. A hold on a
/// connection that has rested is followed every 50 ms for about a second, which covers a small
/// send; then every 350 ms, which a long hold (thousands of files at about 2 ms each) does not
/// notice. The state lives as long as the connection, so back-to-back holds share the budget.
final class ConnectionPinger: Sendable {
    static let interval = TimeAmount.milliseconds(50)
    static let burst = 20
    static let refill = TimeAmount.milliseconds(350)
    /// The most pings in any 10 s.
    static let windowCap = burst + Int(TimeAmount.seconds(10).nanoseconds / refill.nanoseconds)

    private struct State {
        /// Streams holding now, and whether a tick is scheduled.
        var holds = 0, running = false, closed = false
        /// The budget, in time: a ping costs `refill`; it grows as time passes, up to `burst`
        /// pings' worth, from when it was last brought up to date (`at`).
        var allowance: Int64
        var at: NIODeadline
        var sent = 0
    }

    private let connection: any Channel
    private let state: Mutex<State>
    private static let capacity = Int64(burst) * refill.nanoseconds
    private static let pingData = HTTP2PingData(withInteger: 0x5741_5250_5452_4E53)

    init(connection: any Channel) {
        self.connection = connection
        state = Mutex(State(allowance: Self.capacity, at: .now()))
    }

    var sent: Int { state.withLock { $0.sent } }

    /// A stream begins to hold: pings go out until every hold has ended (`end`).
    func begin() {
        let start = state.withLock { s in
            s.holds += 1
            guard !s.running, !s.closed else { return false }
            s.running = true
            return true
        }
        if start { connection.eventLoop.execute { self.tick() } }
    }

    func end() { state.withLock { $0.holds -= 1 } }

    /// The connection has closed.
    func close() { state.withLock { $0.closed = true } }

    /// On the connection's event loop: a ping if the budget allows, then the next tick, while
    /// any stream holds.
    private func tick() {
        let now = NIODeadline.now()
        let (ping, next) = state.withLock { s -> (Bool, TimeAmount?) in
            guard s.holds > 0, !s.closed else {
                s.running = false
                return (false, nil)
            }
            s.allowance = min(Self.capacity, s.allowance + (now - s.at).nanoseconds)
            s.at = now
            let cost = Self.refill.nanoseconds
            guard s.allowance >= cost else { return (false, max(Self.interval, .nanoseconds(cost - s.allowance))) }
            s.allowance -= cost
            s.sent += 1
            return (true, Self.interval)
        }
        // Written to the connection, so it passes the gRPC server's connection handler, which
        // ignores an ack it did not ask for. A grpc-core client counts no ping strikes
        // (chttp2's frame_ping.cc).
        if ping {
            connection.writeAndFlush(HTTP2Frame(streamID: .rootStream, payload: .ping(Self.pingData, ack: false)),
                                     promise: nil)
        }
        if let next { connection.eventLoop.scheduleTask(in: next) { self.tick() } }
    }
}

/// What a receiver's flow control tells about its app, judged by the user-agent of its
/// StartTransfer call.
enum ReceiverKind: Sendable, Equatable {
    /// gRPC Swift (our apps), or a client that names none: it reads on after the connection
    /// ends, so a send is finished once its TCP stack has everything.
    case grpcSwift
    /// grpc-core 1.48 or later ("grpc-c/26.0.0" on): it gives window back as its app takes
    /// messages, and only then (chttp2's flow_control.cc, `DesiredAnnounceSize`).
    case grpcCore
    /// Anything else: grpc-java, other stacks, and grpc-core before 1.48, whose window comes
    /// back as fast as it receives once its app takes any message (`IncomingByteStreamUpdate`),
    /// so its credits say nothing about its app (`creditsFollowApp` false).
    case other(creditsFollowApp: Bool)

    /// The first grpc-core version with the flow control `grpcCore` relies on: 1.48.0 (core
    /// 26.0.0) has `min_progress_size` and `pending_size`; 1.47.0 (core 25.0.0) does not.
    static let firstExactCore = 26

    /// Upstream 2.0.4 sends "grpc-python/1.73.1 grpc-c/48.0.0 (linux; chttp2)"; gRPC Swift none.
    init(userAgent: some Sequence<String>) {
        let agent = userAgent.joined(separator: " ")
        if agent.allSatisfy(\.isWhitespace) || agent.contains("grpc-swift") {
            self = .grpcSwift
        } else if agent.contains("chttp2") {
            self = Self.coreMajor(agent).map { $0 >= Self.firstExactCore } == true ? .grpcCore : .other(creditsFollowApp: false)
        } else {
            self = .other(creditsFollowApp: true)
        }
    }

    /// N in "grpc-c/N.x.y", grpc-core's own version, which every wrapping language reports.
    private static func coreMajor(_ agent: String) -> Int? {
        guard let marker = agent.range(of: "grpc-c/") else { return nil }
        return Int(agent[marker.upperBound...].prefix { $0.isASCII && $0.isNumber })
    }
}

/// Where the gRPC messages of a stream end, in the bytes of its DATA frames: parsed from their
/// 5-byte prefixes as they are written. Keeps the last `capacity` ends, which is more than a
/// settle ever needs (`Delivery.settle(for:)` reaches its cap long before), and what each of
/// those messages carries before compression, as its writer tells (`expect`).
struct MessageLog: Sendable {
    static let capacity = 8192
    /// DATA bytes seen, and messages ended.
    private(set) var total: UInt64 = 0
    private(set) var messages = 0
    /// Something not parsed as messages was written: every tail then counts as unbounded.
    private var broken = false
    private var headerSeen = 0, length: UInt64 = 0, bodyLeft: UInt64 = 0
    /// Message `n` ends at `ends[n % capacity]` and carried `payloads[n % capacity]` bytes
    /// uncompressed (zero when not told); filled as messages end, as most streams carry only a
    /// few.
    private var ends: [UInt64] = []
    private var payloads: [UInt64] = []
    /// What the writer told of messages not yet seen to end, oldest from `next` on. As long as
    /// the writer is ahead of the event loop, which is not long but for a writer that ignores
    /// back-pressure (tests).
    private var expected: [UInt64] = [], next = 0

    /// The stream's writer, before it writes each message, in order: what the message carries
    /// before compression, which its receiver's app has to write. A compressed block of zeros,
    /// a whole MiB to that app, takes about 1 KiB on the wire.
    mutating func expect(payload: UInt64) { expected.append(payload) }

    mutating func scan(_ data: IOData) {
        guard case .byteBuffer(let buffer) = data else {
            broken = true
            total += UInt64(data.readableBytes)
            return
        }
        let view = buffer.readableBytesView
        var i = view.startIndex
        while i < view.endIndex {
            if bodyLeft > 0 {
                let take = min(UInt64(view.endIndex - i), bodyLeft)
                i += Int(take)
                total += take
                bodyLeft -= take
                if bodyLeft == 0 { ended() }
                continue
            }
            // A prefix: the compression flag, then the length, big-endian.
            if headerSeen > 0 { length = length << 8 | UInt64(view[i]) }
            headerSeen += 1
            i += 1
            total += 1
            if headerSeen == 5 {
                bodyLeft = length
                headerSeen = 0
                length = 0
                if bodyLeft == 0 { ended() }
            }
        }
    }

    private mutating func ended() {
        var payload: UInt64 = 0
        if next < expected.count {
            payload = expected[next]
            next += 1
            if next == expected.count {
                expected.removeAll(keepingCapacity: true)
                next = 0
            } else if next >= 1024, next * 2 >= expected.count {
                expected.removeFirst(next)
                next = 0
            }
        }
        if ends.count < Self.capacity {
            ends.append(total)
            payloads.append(payload)
        } else {
            ends[messages % Self.capacity] = total
            payloads[messages % Self.capacity] = payload
        }
        messages += 1
    }

    /// The messages that end within the last `window` bytes, and the bytes their receiver's app
    /// has to take: those from the start of the first of them, or what they carry uncompressed
    /// if that is more. Nil when that reaches past what is kept, or the log is broken.
    func tail(within window: UInt64) -> (messages: Int, bytes: UInt64)? {
        guard !broken else { return nil }
        let cut = total - min(total, window)
        var count = 0
        var payload: UInt64 = 0
        while count < messages {
            guard count < Self.capacity else { return nil }
            let i = (messages - 1 - count) % Self.capacity
            if ends[i] <= cut { return (count, max(total - ends[i], payload)) }
            payload += payloads[i]
            count += 1
        }
        return (count, max(total, payload))
    }
}

/// One StartTransfer stream on our server. Its handler returns once every piece is handed to
/// gRPC, while most of the file can still wait behind HTTP/2 flow control and in socket buffers;
/// `wait` tells when the receiver has it all, as far as this side can see.
///
/// For gRPC Swift (ours) that is when the trailers are out and its TCP stack has acknowledged
/// every byte: it reads on after the connection ends. A grpc-core receiver (upstream) does not.
/// Its gRPC reads eagerly and holds what its app has not taken yet, up to its whole stream window
/// (4 to 64 MiB: thousands of small files, which upstream writes at about 2 ms each), sends
/// nothing when its app is done, and cancels the call when the connection ends (upstream closes
/// its channel on our GOAWAY), which deletes the partial items. Its trailers are therefore held
/// until the stream's flow control shows that its app has taken every message
/// (`holdTrailers`). Other receivers get a settle computed from what they may not have read
/// yet: a best effort, since nothing on the wire tells.
final class Delivery: Sendable {
    enum Outcome: Sendable, Equatable {
        /// The trailers went out and the receiver's TCP stack acknowledged every byte on the
        /// connection, and the rule for its kind says it has everything: a grpc-core receiver's
        /// app had taken every message before the trailers were released (and its settle has
        /// passed), and gRPC Swift reads on after the connection ends. Exact, as far as this side
        /// can tell (`TransferSnapshot.deliveryConfirmed`).
        case delivered
        /// As `delivered` for any other receiver (`ReceiverKind.other`): its TCP stack acknowledged
        /// everything, then a settle computed from what its app may not have read has passed. A
        /// best effort: nothing on the wire tells whether its app has it all.
        case settled
        /// The stream was reset before its trailers went out.
        case cut
        /// The connection closed before the receiver acknowledged everything, or, for a held
        /// send, before its settle was over.
        case connectionLost
        /// The receiver took nothing for `stallLimit`, or, held, began to read nothing within
        /// `firstReadLimit`.
        case stalled
        /// The wait was cancelled; the stream was reset if it was still open.
        case stopped
    }

    let stream: any Channel
    private let connection: (any Channel)?
    /// The connection's; nil if it was not seen accepted, and a hold then waits for whatever
    /// the receiver writes next (its keepalive pings, at least every 10 s for upstream).
    private let pinger: ConnectionPinger?

    private struct Flow {
        /// Set from the stream's pipeline: whether it raised an error, and whether it has ended.
        var errored = false, ended = false
        /// From the request's user-agent; gRPC Swift until it is seen.
        var kind = ReceiverKind.grpcSwift
        /// Flow-controlled bytes written to the stream, and the window its receiver gave back for
        /// them: the sum of its WINDOW_UPDATE increments, the initial window aside. The most
        /// written and not given back at any time bounds what a receiver whose window follows
        /// its app can have left unread.
        var sent: UInt64 = 0, credited: UInt64 = 0, mostOutstanding: UInt64 = 0
        /// Whether the trailers wait for `holdTrailers`, and how that ended: nil while it runs,
        /// then whether the handler may end the stream normally.
        var held = false, released: Bool?
    }

    private let flow = Mutex(Flow())
    private let log = Mutex(MessageLog())
    private let backPressureHidden = Mutex(false)

    init(stream: any Channel, pinger: ConnectionPinger? = nil) {
        self.stream = stream
        connection = stream.parent
        self.pinger = pinger
    }

    /// Tests: the stream's handlers no longer hear that it stopped taking writes (`StreamWatch`),
    /// so that its send writes everything at once however slow the receiver, as a sender does
    /// whose writes outrun the event loop. Set before the first write.
    func hideBackPressure() { backPressureHidden.withLock { $0 = true } }
    fileprivate var hidesBackPressure: Bool { backPressureHidden.withLock { $0 } }

    /// How often `wait` looks, and how far the connection must move to count as progress: more
    /// than keepalive pings and their acks, less than one HTTP/2 data frame.
    static let pollInterval = Duration.milliseconds(25)
    static let progressStep: UInt64 = 16 << 10

    /// The largest DATA frame a held stream puts on the wire (`StreamWatch` splits larger ones).
    /// grpc-core counts a frame as received at its header, so a reader it finds waiting for the
    /// rest of a message can be given window past everything written: what its app has left then
    /// ends within one frame of the end, past the message it waits for (`settle(for:)`).
    static let frameLimit = 16 << 10

    /// What a receiver's app is taken to need per message and per MiB it still has to write. Upstream
    /// 2.0.4 took 1.2 to 2.2 ms a file (logging each) on a loaded laptop, and 1.5 to 2.7 ms a MiB
    /// on its local disk (2026-12-02); slower machines and disks get these margins.
    static let perMessage = Duration.milliseconds(5)
    static let perMiB = Duration.milliseconds(25)
    /// The settle of a receiver that is not held (`ReceiverKind.other`), and how long a stop may
    /// wait past its deadline for a held send that was released (`afterRelease`).
    static let fallbackFloor = Duration.seconds(2)
    static let fallbackCap = Duration.seconds(30)
    static let releaseGrace = Duration.seconds(1)

    /// Called once every piece is written, before the handler returns and so sends the trailers:
    /// for a grpc-core receiver they now wait until `wait` releases them (`trailersReleased`).
    func holdTrailersIfNeeded() {
        flow.withLock { $0.held = $0.kind == .grpcCore }
    }

    /// The handler, once every piece is written: whether to end the stream normally now. Waits
    /// while the trailers are held; false when the hold failed or the stream ended without them.
    func trailersReleased() async -> Bool {
        while true {
            let (held, released, ended) = flow.withLock { ($0.held, $0.released, $0.ended) }
            guard held else { return true }
            if let released { return released }
            if ended { return false }
            guard (try? await Task.sleep(for: Self.pollInterval)) != nil else { return false }
        }
    }

    /// Waits until the receiver has everything, as far as this side can tell. For every
    /// receiver, until the stream has ended by sending its trailers (both sides have then ended
    /// it) and the connection's receiver has acknowledged every byte written to it; bytes queued
    /// for other streams on the connection count too, as they cannot be told apart. For a
    /// grpc-core receiver, first until its app has taken every message (`holdTrailers`), then
    /// `base` and what may be left of the last messages (`settle(for:)`). For other receivers but
    /// gRPC Swift, then a settle computed from what they may not have read, from `fallbackFloor`
    /// to `fallbackCap`: that ends `settled`, not `delivered`, since nothing exact stands behind it.
    /// Fails once the receiver has made no progress for `stallLimit`; a held one that has not
    /// begun to read, once `firstReadLimit` has passed (`holdTrailers`). Cancelling resets the
    /// stream if it is still open; once a hold has released the trailers, only after a grace.
    func wait(stallLimit: Duration, firstReadLimit: Duration, settle base: Duration) async -> Outcome {
        let (kind, held) = flow.withLock { ($0.kind, $0.held) }
        if held {
            if let failed = await holdTrailers(stallLimit: stallLimit, firstReadLimit: firstReadLimit) { return failed }
            return await afterRelease(stallLimit: stallLimit, settle: base + settle(for: kind))
        }
        let outcome = await acknowledged(stallLimit: stallLimit)
        guard outcome == .delivered, kind != .grpcSwift else { return outcome }
        let pause = min(Self.fallbackCap, max(Self.fallbackFloor, base + settle(for: kind)))
        guard (try? await Task.sleep(for: pause)) != nil else { return .stopped }
        return .settled
    }

    /// How long the receiver's app may still need once the stream is delivered.
    ///
    /// Held (grpc-core): its credits passed what was written only once its reader waited for
    /// bytes it did not have, having taken every message before. That is the end (its app asked
    /// for one more message), or a message whose end was still on its way, together with what
    /// followed it: less than one frame, as grpc-core counts a whole frame at its header and
    /// keeps the window it gave for the rest of that message (chttp2's `min_progress_size`).
    ///
    /// Others: what was written and not given back at any time, or everything when their window
    /// does not follow their app.
    func settle(for kind: ReceiverKind) -> Duration {
        let window: UInt64
        switch kind {
        case .grpcSwift: return .zero
        case .grpcCore: window = UInt64(Self.frameLimit)
        case .other(let creditsFollowApp):
            window = creditsFollowApp ? flow.withLock { $0.mostOutstanding } : .max
        }
        guard let tail = log.withLock({ $0.tail(within: window) }) else { return Self.fallbackCap }
        return Self.cost(messages: tail.messages, bytes: tail.bytes)
    }

    static func cost(messages: Int, bytes: UInt64) -> Duration {
        let total = perMessage * min(messages, 1_000_000) + perMiB * Int(min(bytes, 1 << 50)) / (1 << 20)
        return min(total, .seconds(3600))
    }

    /// Once the hold released the trailers, the receiver's call ends normally whatever this side
    /// does; what is left is to stay connected while its app takes the last of it (`settle`). A
    /// cancel (a stop's deadline) would only cut that short and report a delivered send failed,
    /// so it takes effect only after `settle` and `releaseGrace` more.
    private func afterRelease(stallLimit: Duration, settle: Duration) async -> Outcome {
        let work = Task.detached { [self] () -> Outcome in
            let outcome = await acknowledged(stallLimit: stallLimit)
            guard outcome == .delivered else { return outcome }
            guard (try? await Task.sleep(for: settle)) != nil else { return .stopped }
            // Upstream keeps its connection open: one that went meanwhile may have taken the end.
            guard connection?.isActive == true else { return .connectionLost }
            return .delivered
        }
        let grace = settle + Self.releaseGrace
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            Task.detached {
                try? await Task.sleep(for: grace)
                work.cancel()
            }
        }
    }

    /// Keeps the trailers back until the receiver's window updates add up to more than every byte
    /// written. grpc-core gives window back as its app takes messages, and only then, and gives
    /// more than it got only to a reader waiting for bytes it does not have: having taken every
    /// message before (chttp2's flow_control.cc, `DesiredAnnounceSize`; normally 5 more, the
    /// prefix of a next message, once its app has taken the last one and asks for another). It
    /// sends those updates lazily, with whatever it writes next, so the connection's pings
    /// (`ConnectionPinger`) make it write. Nil once released; otherwise why the hold failed, and
    /// the stream has been reset or has ended.
    ///
    /// Credits that stop moving for `stallLimit` fail it, but only once there were any: grpc-core
    /// gives a stream no window until its app asks for a first message, and upstream first
    /// deletes what the transfer will overwrite (`clean_existing_files`, a whole folder tree
    /// perhaps), so a send that fit in the window is all written long before then. Until the
    /// first credit, `firstReadLimit` bounds the wait instead.
    private func holdTrailers(stallLimit: Duration, firstReadLimit: Duration) async -> Outcome? {
        // Every piece the handler wrote was handed to the event loop before it returned; once
        // the loop has run them through `StreamWatch`, `sent` is the stream's total.
        _ = try? await stream.eventLoop.submit {}.get()
        // The stream reads from `StreamWatch` (`isReading`); in case nothing came since its last
        // read, ask once more: the gRPC handlers after it hold back any read that passes them.
        stream.eventLoop.execute { [stream] in
            try? stream.pipeline.syncOperations.context(handlerType: StreamWatch.self).read()
        }
        func fail(_ outcome: Outcome) -> Outcome {
            if outcome == .stopped || outcome == .stalled { stream.close(promise: nil) }
            flow.withLock { $0.released = false }
            return outcome
        }
        // The release follows the receiver's app within a ping interval and a round trip.
        pinger?.begin()
        defer { pinger?.end() }
        let clock = ContinuousClock()
        let start = clock.now
        var credited = flow.withLock { $0.credited }
        var moved = start
        while true {
            guard (try? await Task.sleep(for: Self.pollInterval)) != nil else { return fail(.stopped) }
            let f = flow.withLock { (ended: $0.ended, errored: $0.errored, sent: $0.sent, credited: $0.credited) }
            // Ended without our trailers: reset, or its connection closed.
            if f.ended { return fail(f.errored ? .cut : .connectionLost) }
            if f.credited > f.sent {
                flow.withLock { $0.released = true }
                return nil
            }
            if f.credited != credited {
                credited = f.credited
                moved = clock.now
            } else if f.credited == 0 ? clock.now - start >= firstReadLimit : clock.now - moved >= stallLimit {
                return fail(.stalled)
            }
        }
    }

    /// The trailers' part of `wait`: until the stream has ended cleanly and the connection's
    /// receiver has acknowledged every byte, or it made no progress for `stallLimit`.
    private func acknowledged(stallLimit: Duration) async -> Outcome {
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
            let ended = flow.withLock { (errored: $0.errored, ended: $0.ended) }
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

    fileprivate func sawError() { flow.withLock { $0.errored = true } }
    fileprivate func sawEnd() { flow.withLock { $0.ended = true } }
    fileprivate func sawRequest(userAgent: some Sequence<String>) {
        let kind = ReceiverKind(userAgent: userAgent)
        flow.withLock { $0.kind = kind }
    }

    /// The handler, before it writes each piece, in order: the bytes the piece carries before
    /// compression, which the receiver's app writes and the settle prices (`MessageLog.expect`).
    /// The handler is the stream's only writer, so its messages reach `StreamWatch` in this order.
    func willWrite(payload bytes: Int) { log.withLock { $0.expect(payload: UInt64(bytes)) } }

    /// From the event loop, for every DATA payload written.
    fileprivate func wrote(_ payload: HTTP2Frame.FramePayload.Data) {
        log.withLock { $0.scan(payload.data) }
        flow.withLock { f in
            f.sent += UInt64(payload.data.readableBytes + (payload.paddingBytes ?? 0))
            f.mostOutstanding = max(f.mostOutstanding, f.sent - min(f.sent, f.credited))
        }
    }

    fileprivate func credited(_ bytes: Int) { flow.withLock { $0.credited += UInt64(bytes) } }

    /// Every receiver but gRPC Swift: the stream keeps reading, so that its window updates arrive.
    fileprivate var isReading: Bool { flow.withLock { $0.kind != .grpcSwift } }
    /// A grpc-core receiver: DATA frames go out no larger than `frameLimit`.
    fileprivate var splitsFrames: Bool { flow.withLock { $0.kind == .grpcCore } }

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

/// First in a stream's pipeline, next to the stream itself. It sees what the stream raises (an
/// error before it ends means a reset, sent or received, not both sides finishing), every DATA
/// frame written to it, which it splits for a grpc-core receiver (`Delivery.frameLimit`), and
/// every WINDOW_UPDATE its receiver sends. For every receiver but gRPC Swift it keeps the stream
/// reading so that those arrive: the gRPC handlers after it ask for nothing more once the request
/// has ended.
private final class StreamWatch: ChannelDuplexHandler {
    typealias InboundIn = HTTP2Frame.FramePayload
    typealias OutboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload
    private let delivery: Delivery

    init(_ delivery: Delivery) { self.delivery = delivery }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .windowUpdate(let increment) = unwrapInboundIn(data) { delivery.credited(increment) }
        context.fireChannelRead(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.fireChannelReadComplete()
        // Once the request has ended only control frames can come.
        if delivery.isReading { context.read() }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard case .data(var payload) = unwrapOutboundIn(data) else {
            context.write(data, promise: promise)
            return
        }
        delivery.wrote(payload)
        guard delivery.splitsFrames, case .byteBuffer(var rest) = payload.data,
              rest.readableBytes > Delivery.frameLimit else {
            context.write(data, promise: promise)
            return
        }
        while rest.readableBytes > Delivery.frameLimit, let part = rest.readSlice(length: Delivery.frameLimit) {
            context.write(wrapOutboundOut(.data(.init(data: .byteBuffer(part)))), promise: nil)
        }
        payload.data = .byteBuffer(rest)
        context.write(wrapOutboundOut(.data(payload)), promise: promise)
    }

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
/// stream under the op it asks for, before its handler can run, and notes from its user-agent
/// what kind of receiver it is (`ReceiverKind`). That relies on the transport adding it after
/// NIOAsyncChannelHandler, which forwards each read before its consumer gets it.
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
            if isStartTransfer { delivery.sawRequest(userAgent: metadata[stringValues: "user-agent"]) }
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
