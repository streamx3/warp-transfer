// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import NIOCore
import NIOHTTP2
import Synchronization
import Testing
import WarpWire
@testable import WarpCore

/// Upstream's gRPC (grpc-core) reads a send as fast as it arrives and holds what its app has not
/// taken yet, up to its whole window: thousands of small files, which its app writes one at a
/// time. It sends nothing when its app is done, and cancels the call when the connection ends,
/// deleting what it received. Live on 2026-12-02, a send reported finished once upstream's TCP
/// stack had every byte lost 5,000 small files to the GOAWAY that followed.
///
/// The receiver here stands in for upstream: a gRPC Swift client that calls StartTransfer under
/// another session's ident with upstream's user-agent. Its window is larger than the transfer,
/// and its connection's settings are acknowledged before the call (a ping first), so its own flow
/// control gives nothing back; it gives window back as grpc-core does instead: as its app takes
/// each message, and 5 more once its app has taken the last one and waits for another. Its app
/// takes one piece, then waits for a gate before each next one.
@Suite(.serialized) struct HeldTrailersTests {
    static let upstream = "grpc-python/1.73.1 grpc-c/48.0.0 (linux; chttp2)"

    struct Offer {
        let a: WarpSession, b: WarpSession, aPort: UInt16
        let id: TransferID, bid: TransferID
        /// The pieces the send writes: one per file and folder.
        let pieces: Int
    }

    /// A offers B a folder of 40 files, all small but the first (100 kB, one piece). B leaves the
    /// offer waiting: the stand-in takes it
    /// in B's name. A fails no hold for a stall unless a test sets `stallLimit`: a stalled pool
    /// in a full run can hold a test's gate closed for half a minute. However `body` ends, both
    /// sessions stop and their files go.
    static func withOffer(onSenderEvent: (@Sendable (WarpEvent) -> Void)? = nil,
                          stallLimit: Duration = .seconds(600),
                          prepare: (WarpSession) async -> Void = { _ in },
                          _ body: (Offer) async throws -> Void) async throws {
        let (a, aDownloads, aPort) = try LoopbackTests.makeSession("Uniform", compression: false, onEvent: onSenderEvent)
        let (b, bDownloads, bPort) = try LoopbackTests.makeSession("Victor", compression: false)
        let src = try Scratch()
        defer {
            for folder in [aDownloads, bDownloads, src.root] { try? FileManager.default.removeItem(at: folder) }
        }
        do {
            await a.setStallLimit(stallLimit)
            await prepare(a)
            try await LoopbackTests.connectPair(a, b, bPort: bPort)
            for i in 0..<40 { try src.write("many/f\(i).txt", Data(repeating: UInt8(i), count: i == 0 ? 100_000 : 2000)) }
            let id = try await a.send([src.url("many")], to: b.connectID)
            let bid = TransferID(peer: a.connectID, key: id.key)
            try await LoopbackTests.until("offer at B") {
                await SendDrainTests.transfer(b, bid)?.state == .waitingForPermission
            }
            try await body(Offer(a: a, b: b, aPort: aPort, id: id, bid: bid, pieces: 41))
        } catch {
            await a.stop()
            await b.stop()
            throw error
        }
        await a.stop()
        await b.stop()
    }

    /// What the stand-in's app has read, and how its call ended. Its app waits for `gate` before
    /// each piece but the first, and for `askAgain` before it asks for a piece after the last;
    /// the stand-in stays connected until `hangUp`, as upstream does after a receive: hanging up
    /// at once could end the connection before the sender saw its trailers acknowledged.
    final class Receipt: Sendable {
        let gate = Gate(), askAgain = Gate(), hangUp = Gate()
        private let state = Mutex((read: 0, outcome: String?.none))
        var read: Int { state.withLock { $0.read } }
        var outcome: String? { state.withLock { $0.outcome } }
        func took() { state.withLock { $0.read += 1 } }
        func ended(_ outcome: String) { state.withLock { $0.outcome = outcome } }

        init(asksAgain: Bool = true) {
            if asksAgain { askAgain.open() }
        }
    }

    /// Calls StartTransfer on A for the offer, as B, and reads until the call ends. `credits`:
    /// gives window back as grpc-core does.
    static func receive(_ f: Offer, userAgent: String, credits: Bool = true, into receipt: Receipt,
                        window: CreditWindow = CreditWindow()) async {
        var handle: ClientHandle<PosixClient>?
        do {
            let transport = try PosixClient(
                target: resolvableTarget(IPAddress("127.0.0.1")!, port: f.aPort),
                transportSecurity: .tls { $0.serverCertificateVerification = .noVerification },
                config: .defaults {
                    $0.http2.targetWindowSize = 64 << 20
                    // As grpc-core allows (it raises its own up to 16 MiB).
                    $0.http2.maxFrameSize = 4 << 20
                    $0.channelDebuggingCallbacks.onCreateHTTP2Stream = { window.attach($0) }
                })
            let client = ClientHandle(transport: transport)
            handle = client
            let warp = WireWarp.Client(wrapping: client.client)
            // A stream opened before the server has our settings starts with the default 64 KiB
            // window, and our HTTP/2 stack tops it up to 64 MiB on its first DATA frame: window
            // that A would count as given back.
            var caller = WireCaller()
            caller.ident = f.b.connectID.rawValue
            _ = try await warp.ping(caller)
            var ref = WireOpRef()
            ref.ident = f.b.connectID.rawValue
            ref.opKey = f.id.key
            ref.hostname = "victor"
            try await warp.startTransfer(ref, metadata: ["user-agent": .string(userAgent)]) { response in
                for try await piece in response.messages {
                    if receipt.read > 0 { await receipt.gate.wait() }
                    receipt.took()
                    guard credits else { continue }
                    // The message's bytes on the wire: its length prefix and itself.
                    window.give(5 + (try piece.serializedBytes() as [UInt8]).count)
                    if receipt.read == f.pieces {
                        // Its app took the last piece and asks for another: grpc-core gives the
                        // window for the next message's prefix.
                        await receipt.askAgain.wait()
                        window.give(5)
                    }
                }
            }
            receipt.ended("ok")
        } catch {
            receipt.ended("error: \(error)")
        }
        await receipt.hangUp.wait()
        handle?.close()
    }

    @Test func aGRPCCoreReceiverIsFinishedOnlyOnceItsAppHasReadEverything() async throws {
        let receipt = Receipt()
        let window = CreditWindow()
        let readAtFinished = Mutex<Int?>(nil)
        try await Self.withOffer(onSenderEvent: { event in
            if case .transfer(let t) = event, t.direction == .outgoing, t.state == .finished {
                readAtFinished.withLock { $0 = $0 ?? receipt.read }
            }
        }) { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt, window: window) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            // Every piece is written, and the receiver's TCP stack has them; its app has one.
            for _ in 0..<10 {
                #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .transferring)
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(await f.a.hasActiveTransfers())
            #expect(receipt.outcome == nil)
            receipt.gate.open()
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .finished)
            #expect(readAtFinished.withLock { $0 } == f.pieces)
            // What the share extension does once a send is finished.
            await f.a.stop()
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
            #expect(receipt.read == f.pieces)
            // The 100 kB piece too went in frames of at most 16 KiB (`Delivery.frameLimit`).
            #expect(window.largestData > 0)
            #expect(window.largestData <= 16 << 10)
        }
    }

    /// The receiver's app has taken the last piece but not finished with it: its window covers
    /// exactly what was written, which does not release the trailers. It does once its app asks
    /// for more.
    @Test func theLastPieceCountsOnceTheReceiverAsksForMore() async throws {
        let receipt = Receipt(asksAgain: false)
        try await Self.withOffer { f in
            defer { receipt.gate.open(); receipt.askAgain.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            receipt.gate.open()
            try await LoopbackTests.until("receiver read everything", timeout: 20) { receipt.read == f.pieces }
            for _ in 0..<10 {
                #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .transferring)
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(receipt.outcome == nil)
            receipt.askAgain.open()
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .finished)
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
        }
    }

    /// The receiver's app is still reading when the session stops: `stop()` waits
    /// `drainTimeout`, then cuts the send, which fails rather than passing for finished.
    @Test func stopGivesUpOnAHeldSendAfterTheDrainTimeout() async throws {
        let receipt = Receipt()
        try await Self.withOffer(prepare: { await $0.setDrainTimeout(.seconds(1)) }) { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            let started = ContinuousClock.now
            try await SendDrainTests.stop(f.a, within: 12)
            #expect(ContinuousClock.now - started >= .seconds(1))
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state
                    == .failed("Stopped before the other device confirmed it had all of it"))
            receipt.gate.open()
            receipt.hangUp.open()
            await call.value
            // Reset, not ended normally: upstream then deletes what it has, and knows it failed.
            #expect(receipt.outcome?.hasPrefix("error") == true)
        }
    }

    /// A stop while the receiver's app reads, which it finishes within the stop's budget: the
    /// stop waits, and the send is finished.
    @Test func stopWaitsForAHeldSendThatFinishes() async throws {
        let receipt = Receipt()
        try await Self.withOffer(prepare: { await $0.setDrainTimeout(.seconds(25)) }) { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            let stopped = Task { await f.a.stop() }
            try await LoopbackTests.until("stopping", timeout: 20) { await f.a.isStopping }
            try await Task.sleep(for: .milliseconds(300))
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .transferring)
            receipt.gate.open()
            await stopped.value
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .finished)
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
            #expect(receipt.read == f.pieces)
        }
    }

    /// The stop's deadline comes after the receiver's app has taken everything and its call
    /// ended normally, while the send settles: it is let settle and is finished, not failed.
    @Test func aStopDuringTheSettleLetsItFinish() async throws {
        let receipt = Receipt()
        try await Self.withOffer(prepare: { a in
            await a.setDrainTimeout(.milliseconds(500))
            await a.setDeliverySettle(.milliseconds(2500))
        }) { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            receipt.gate.open()
            try await LoopbackTests.until("receiver's call ended", timeout: 20) { receipt.outcome != nil }
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .transferring)
            await f.a.stop()
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .finished)
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
        }
    }

    /// Cancelled on this side while held: the stream is reset, never ended normally, or the
    /// receiver would keep a truncated transfer.
    @Test func cancellingAHeldSendResetsIt() async throws {
        let receipt = Receipt()
        try await Self.withOffer { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            await f.a.cancel(f.id)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .stoppedBySender)
            receipt.gate.open()
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome?.hasPrefix("error") == true)
            #expect(await !f.a.hasActiveTransfers())
        }
    }

    /// The receiver stops it while held (StopTransfer): the stream is reset too.
    @Test func aReceiverStopEndsAHeldSend() async throws {
        let receipt = Receipt()
        try await Self.withOffer { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            var halt = WireHalt()
            halt.op.ident = f.b.connectID.rawValue
            halt.op.opKey = f.id.key
            await f.a.remoteStopped(halt)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .stoppedByReceiver)
            receipt.gate.open()
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome?.hasPrefix("error") == true)
        }
    }

    /// The receiver's connection drops while held: the send fails, never finishes.
    @Test func aHeldSendWhoseConnectionDropsFails() async throws {
        let receipt = Receipt()
        let window = CreditWindow()
        try await Self.withOffer { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt, window: window) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            window.dropConnection()
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            let state = await SendDrainTests.transfer(f.a, f.id)?.state
            #expect(state == .failed("Connection lost before the other device confirmed it had all of it")
                    || state == .failed("The transfer was cut off before the other device had all of it"))
            receipt.gate.open()
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome?.hasPrefix("error") == true)
        }
    }

    /// The receiver's app takes nothing more: the send fails after `stallLimit`, and the receiver
    /// is told (upstream keeps its row "transferring" until it is).
    @Test func aHeldSendWhoseReceiverStopsReadingFails() async throws {
        let receipt = Receipt()
        try await Self.withOffer(stallLimit: .seconds(2)) { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilEnded("sender gave up", f.a, f.id)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .failed("The other device stopped taking data"))
            #expect(receipt.read < f.pieces)
            try await LoopbackTests.until("receiver told", timeout: 20) {
                await SendDrainTests.transfer(f.b, f.bid)?.state == .failed("The other device reported an error")
            }
            receipt.gate.open()
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome?.hasPrefix("error") == true)
        }
    }

    /// Receivers whose window says nothing certain about their app are not waited for: grpc-java,
    /// and grpc-core before 1.48, which gives back what it received once its app takes anything.
    /// Such a send is finished once their TCP stack has it all and a settle has passed, at least
    /// `Delivery.fallbackFloor`: a best effort.
    @Test(arguments: ["grpc-java-okhttp/1.68.1", "grpc-python/1.44.0 grpc-c/22.0.0 (linux; chttp2)"])
    func otherReceiversAreNotHeld(userAgent: String) async throws {
        let receipt = Receipt()
        try await Self.withOffer { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: userAgent, credits: false, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            let delivering = ContinuousClock.now
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            #expect(ContinuousClock.now - delivering >= .milliseconds(1500))
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .finished)
            #expect(receipt.read < f.pieces)
            receipt.gate.open()
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
            #expect(receipt.read == f.pieces)
        }
    }
}

/// The parts of `Delivery` that need no connection.
struct DeliveryAccountingTests {
    @Test func receiversAreToldApartByTheirUserAgent() {
        #expect(ReceiverKind(userAgent: []) == .grpcSwift)
        #expect(ReceiverKind(userAgent: [""]) == .grpcSwift)
        #expect(ReceiverKind(userAgent: ["grpc-swift-nio/1.21.0"]) == .grpcSwift)
        #expect(ReceiverKind(userAgent: [HeldTrailersTests.upstream]) == .grpcCore)
        #expect(ReceiverKind(userAgent: ["grpc-c++/1.62.0 grpc-c/39.0.0 (windows; chttp2)"]) == .grpcCore)
        #expect(ReceiverKind(userAgent: ["grpc-python/1.48.0 grpc-c/26.0.0 (linux; chttp2)"]) == .grpcCore)
        #expect(ReceiverKind(userAgent: ["grpc-python/1.47.0 grpc-c/25.0.0 (linux; chttp2)"])
                == .other(creditsFollowApp: false))
        #expect(ReceiverKind(userAgent: ["grpc-python/1.30.2 grpc-c/10.0.0 (linux; chttp2)"])
                == .other(creditsFollowApp: false))
        #expect(ReceiverKind(userAgent: ["something (linux; chttp2)"]) == .other(creditsFollowApp: false))
        #expect(ReceiverKind(userAgent: ["grpc-java-okhttp/1.68.1"]) == .other(creditsFollowApp: true))
        #expect(ReceiverKind(userAgent: ["grpc-go/1.70.0"]) == .other(creditsFollowApp: true))
    }

    /// Messages as gRPC frames them: a flag, a big-endian length, the bytes.
    static func framed(_ lengths: [Int]) -> [UInt8] {
        lengths.flatMap { n in
            [0, UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]
                + [UInt8](repeating: 7, count: n)
        }
    }

    @Test func messageEndsAreFoundAcrossDataFrames() throws {
        let bytes = Self.framed([10, 0, 20000])
        var log = MessageLog()
        // Cut inside the second prefix and inside the last message.
        for range in [0..<17, 17..<18, 18..<9000, 9000..<bytes.count] {
            log.scan(.byteBuffer(ByteBuffer(bytes: bytes[range])))
        }
        #expect(log.total == 20025)
        #expect(log.messages == 3)
        #expect(try #require(log.tail(within: 16 << 10)) == (1, 20005))
        #expect(try #require(log.tail(within: 20010)) == (2, 20010))
        #expect(try #require(log.tail(within: .max)) == (3, 20025))
        #expect(try #require(log.tail(within: 0)) == (0, 0))
    }

    @Test func aTailPastWhatIsKeptIsUnbounded() throws {
        var log = MessageLog()
        log.scan(.byteBuffer(ByteBuffer(bytes: Self.framed(Array(repeating: 0, count: MessageLog.capacity + 10)))))
        #expect(try #require(log.tail(within: 50)) == (10, 50))
        #expect(log.tail(within: .max) == nil)
    }

    @Test func costGrowsWithMessagesAndBytes() {
        #expect(Delivery.cost(messages: 0, bytes: 0) == .zero)
        #expect(Delivery.cost(messages: 200, bytes: 0) == .seconds(1))
        #expect(Delivery.cost(messages: 0, bytes: 40 << 20) == .seconds(1))
    }
}

/// The stand-in's stream, to which it writes window updates as grpc-core would. Written from a
/// handler first in its pipeline: gRPC's handlers after it take only request parts. It also
/// notes the largest DATA frame that arrives.
final class CreditWindow: Sendable {
    private let stream = Mutex<(any Channel)?>(nil)
    private let largest = Mutex(0)
    var largestData: Int { largest.withLock { $0 } }

    func attach(_ channel: any Channel) -> EventLoopFuture<Void> {
        stream.withLock { $0 = channel }
        return channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.addHandler(UpdateWriter(self), position: .first)
        }
    }

    func give(_ bytes: Int) {
        guard let channel = stream.withLock({ $0 }) else { return }
        channel.eventLoop.execute {
            guard let context = try? channel.pipeline.syncOperations.context(handlerType: UpdateWriter.self) else { return }
            context.writeAndFlush(NIOAny(HTTP2Frame.FramePayload.windowUpdate(windowSizeIncrement: bytes)), promise: nil)
        }
    }

    fileprivate func saw(_ bytes: Int) { largest.withLock { $0 = max($0, bytes) } }

    /// Closes the stand-in's TCP connection, as a receiver whose network goes away.
    func dropConnection() {
        stream.withLock { $0 }?.parent?.close(promise: nil)
    }

    private final class UpdateWriter: ChannelDuplexHandler {
        typealias InboundIn = HTTP2Frame.FramePayload
        typealias OutboundIn = HTTP2Frame.FramePayload
        private let window: CreditWindow
        init(_ window: CreditWindow) { self.window = window }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .data(let payload) = unwrapInboundIn(data) { window.saw(payload.data.readableBytes) }
            context.fireChannelRead(data)
        }
    }
}

extension WarpSession {
    func setDeliverySettle(_ base: Duration) { deliverySettle = base }
}
