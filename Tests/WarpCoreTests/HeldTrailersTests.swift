// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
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
        /// The pieces the send writes: one per folder and small file, and a large file's blocks.
        let pieces: Int
        /// Whether A offered compression, which the stand-in then asks for.
        let zlib: Bool
    }

    /// A offers B a folder of 40 files, all small but the first (100 kB, one piece). B leaves the
    /// offer waiting: the stand-in takes it
    /// in B's name. A fails no hold for a stall unless a test sets `stallLimit` or
    /// `firstReadLimit`: a stalled pool in a full run can hold a test's gate closed for half a
    /// minute. However `body` ends, both sessions stop and their files go.
    ///
    /// `firstFile` and `smallFiles` change the folder; `compress`, whether A offers compression.
    static func withOffer(onSenderEvent: (@Sendable (WarpEvent) -> Void)? = nil,
                          stallLimit: Duration = .seconds(600), firstReadLimit: Duration = .seconds(600),
                          compress: Bool = false, firstFile: Int = 100_000, smallFiles: Int = 39,
                          prepare: (WarpSession) async -> Void = { _ in },
                          _ body: (Offer) async throws -> Void) async throws {
        try await withOffers(1, onSenderEvent: onSenderEvent, stallLimit: stallLimit, firstReadLimit: firstReadLimit,
                             compress: compress, firstFile: firstFile, smallFiles: smallFiles,
                             prepare: prepare) { try await body($0[0]) }
    }

    /// `withOffer`, with `count` offers of such a folder, each its own transfer.
    static func withOffers(_ count: Int, onSenderEvent: (@Sendable (WarpEvent) -> Void)? = nil,
                           stallLimit: Duration = .seconds(600), firstReadLimit: Duration = .seconds(600),
                           compress: Bool = false, firstFile: Int = 100_000, smallFiles: Int = 39,
                           prepare: (WarpSession) async -> Void = { _ in },
                           _ body: ([Offer]) async throws -> Void) async throws {
        let (a, aDownloads, aPort) = try LoopbackTests.makeSession("Uniform", compression: false, onEvent: onSenderEvent)
        let (b, bDownloads, bPort) = try LoopbackTests.makeSession("Victor", compression: false)
        let src = try Scratch()
        defer {
            for folder in [aDownloads, bDownloads, src.root] { try? FileManager.default.removeItem(at: folder) }
        }
        do {
            await a.setStallLimit(stallLimit)
            await a.setFirstReadLimit(firstReadLimit)
            await prepare(a)
            try await LoopbackTests.connectPair(a, b, bPort: bPort)
            var offers: [Offer] = []
            // A file goes in blocks, and one whose size is a multiple of the block size ends with
            // an empty one (`PieceSource`).
            let pieces = 1 + (firstFile / (await a.currentConfiguration().blockSize) + 1) + smallFiles
            for k in 0..<count {
                for i in 0...smallFiles {
                    try src.write("many\(k)/f\(i).txt", Data(repeating: UInt8(i), count: i == 0 ? firstFile : 2000))
                }
                let id = try await a.send([src.url("many\(k)")], to: b.connectID, options: SendOptions(compress: compress))
                let bid = TransferID(peer: a.connectID, key: id.key)
                try await LoopbackTests.until("offer at B") {
                    await SendDrainTests.transfer(b, bid)?.state == .waitingForPermission
                }
                offers.append(Offer(a: a, b: b, aPort: aPort, id: id, bid: bid, pieces: pieces, zlib: compress))
            }
            try await body(offers)
        } catch {
            await a.stop()
            await b.stop()
            throw error
        }
        await a.stop()
        await b.stop()
    }

    /// What the stand-in's app has read, and how its call ended. Its app waits for `start`
    /// before the first piece (open unless `startsAtOnce` is false), for `gate` before each
    /// piece after it, and for `askAgain` before it asks for a piece after the last; the
    /// stand-in stays connected until `hangUp`, as upstream does after a receive: hanging up at
    /// once could end the connection before the sender saw its trailers acknowledged.
    final class Receipt: Sendable {
        let start = Gate(), gate = Gate(), askAgain = Gate(), hangUp = Gate()
        private let state = Mutex((read: 0, outcome: String?.none, lastTaken: ContinuousClock.Instant?.none))
        var read: Int { state.withLock { $0.read } }
        var outcome: String? { state.withLock { $0.outcome } }
        /// When its app took the last piece it read: before it gave the window for that piece,
        /// so before any release that piece allowed.
        var lastTakenAt: ContinuousClock.Instant? { state.withLock { $0.lastTaken } }
        func took() {
            state.withLock {
                $0.read += 1
                $0.lastTaken = .now
            }
        }
        func ended(_ outcome: String) { state.withLock { $0.outcome = outcome } }

        init(startsAtOnce: Bool = true, asksAgain: Bool = true) {
            if startsAtOnce { start.open() }
            if asksAgain { askAgain.open() }
        }

        /// Lets everything through.
        func openAll() {
            for g in [start, gate, askAgain, hangUp] { g.open() }
        }
    }

    /// The stand-in's transport: windows larger than any transfer here, so that its own flow
    /// control gives nothing back, and no limit on the control frames it takes, as grpc-core
    /// keeps none: it acknowledges every ping its server sends. `onStream` gets each stream,
    /// `onConnection` the connection.
    static func standInConfig(onConnection: (@Sendable (any Channel) -> EventLoopFuture<Void>)? = nil,
                              onStream: (@Sendable (any Channel) -> EventLoopFuture<Void>)? = nil) -> PosixClient.Config {
        .defaults {
            $0.http2.targetWindowSize = 64 << 20
            // As grpc-core allows (it raises its own up to 16 MiB).
            $0.http2.maxFrameSize = 4 << 20
            $0.http2.rateLimits.controlFrames = RateLimit(maxCount: Int(UInt16.max), window: .seconds(10))
            $0.channelDebuggingCallbacks.onCreateTCPConnection = onConnection
            $0.channelDebuggingCallbacks.onCreateHTTP2Stream = onStream
        }
    }

    /// How the stand-in gives window back.
    enum Credits {
        /// As grpc-core does: each message's bytes as its app takes it, and 5 more once its app
        /// has taken the last one and asks for another.
        case asRead
        /// All of it in one update, with the 5, once its app has taken the last message: its
        /// first credit releases a hold.
        case atEnd
        /// None: only what its own flow control gives, which here is nothing.
        case none
    }

    /// Calls StartTransfer on A for the offer, as B, and reads until the call ends.
    static func receive(_ f: Offer, userAgent: String, credits: Credits = .asRead, into receipt: Receipt,
                        window: CreditWindow = CreditWindow()) async {
        var handle: ClientHandle<PosixClient>?
        do {
            let transport = try PosixClient(
                target: resolvableTarget(IPAddress("127.0.0.1")!, port: f.aPort),
                transportSecurity: .tls { $0.serverCertificateVerification = .noVerification },
                config: standInConfig(onStream: { window.attach($0) }))
            let client = ClientHandle(transport: transport)
            handle = client
            let warp = WireWarp.Client(wrapping: client.client)
            try await settings(warp, as: f.b)
            try await read(f, on: warp, userAgent: userAgent, credits: credits, into: receipt, window: window)
            receipt.ended("ok")
        } catch {
            receipt.ended("error: \(error)")
        }
        await receipt.hangUp.wait()
        handle?.close()
    }

    /// A stream opened before the server has the stand-in's settings starts with the default
    /// 64 KiB window, and its HTTP/2 stack tops it up to 64 MiB on its first DATA frame: window
    /// that A would count as given back. A first call has them acknowledged.
    static func settings(_ warp: WireWarp.Client<PosixClient>, as b: WarpSession) async throws {
        var caller = WireCaller()
        caller.ident = b.connectID.rawValue
        _ = try await warp.ping(caller)
    }

    /// The StartTransfer call itself, read as `receive` describes. `tag` names the call to a
    /// `CreditRouter`.
    static func read(_ f: Offer, on warp: WireWarp.Client<PosixClient>, userAgent: String, credits: Credits,
                     into receipt: Receipt, window: CreditWindow, tag: String? = nil) async throws {
        var ref = WireOpRef()
        ref.ident = f.b.connectID.rawValue
        ref.opKey = f.id.key
        ref.hostname = "victor"
        ref.zlib = f.zlib
        var metadata: Metadata = ["user-agent": .string(userAgent)]
        if let tag { metadata.addString(tag, forKey: CreditRouter.header) }
        try await warp.startTransfer(ref, metadata: metadata) { response in
            // Upstream deletes what the transfer will overwrite before it reads anything.
            await receipt.start.wait()
            // Taken and not given back yet (`Credits.atEnd`).
            var owed = 0
            for try await piece in response.messages {
                if receipt.read > 0 { await receipt.gate.wait() }
                receipt.took()
                // The message's bytes on the wire: its length prefix and itself.
                let bytes = 5 + (try piece.serializedBytes() as [UInt8]).count
                switch credits {
                case .none: continue
                case .asRead: window.give(bytes)
                case .atEnd: owed += bytes
                }
                if receipt.read == f.pieces {
                    // Its app took the last piece and asks for another: grpc-core gives the
                    // window for the next message's prefix.
                    await receipt.askAgain.wait()
                    window.give(owed + 5)
                }
            }
        }
    }

    /// A stand-in whose calls all share one connection to A, as upstream's do: it runs a
    /// receive for each transfer it accepts on a thread pool, all on its one channel to the
    /// sender. Each call names its `CreditWindow` in a header (`CreditRouter`).
    final class SharedStandIn: Sendable {
        private let handle: ClientHandle<PosixClient>
        private let warp: WireWarp.Client<PosixClient>
        private let router: CreditRouter

        init(_ f: Offer) async throws {
            let router = CreditRouter()
            let transport = try PosixClient(
                target: resolvableTarget(IPAddress("127.0.0.1")!, port: f.aPort),
                transportSecurity: .tls { $0.serverCertificateVerification = .noVerification },
                config: HeldTrailersTests.standInConfig(onStream: { router.attach($0) }))
            handle = ClientHandle(transport: transport)
            warp = WireWarp.Client(wrapping: handle.client)
            self.router = router
            try await HeldTrailersTests.settings(warp, as: f.b)
        }

        /// `HeldTrailersTests.receive` for the offer, on the shared connection, with upstream's
        /// user-agent. Hanging up is `close()`, for every call at once.
        func receive(_ f: Offer, into receipt: Receipt) async {
            let window = CreditWindow()
            let tag = String(f.id.key)
            router.add(window, as: tag)
            do {
                try await HeldTrailersTests.read(f, on: warp, userAgent: HeldTrailersTests.upstream, credits: .asRead,
                                                 into: receipt, window: window, tag: tag)
                receipt.ended("ok")
            } catch {
                receipt.ended("error: \(error)")
            }
        }

        func close() { handle.close() }
    }

    /// Samples A's ping count every 100 ms until stopped. Each count is read between `before`
    /// and `after`: the pings between two samples were all sent between the first's `before`
    /// and the second's `after`.
    final class PingSamples: Sendable {
        private let samples = Mutex<[(before: ContinuousClock.Instant, after: ContinuousClock.Instant, pings: Int)]>([])
        private let task = Mutex<Task<Void, Never>?>(nil)

        init(_ a: WarpSession) {
            let sampling = Task { [self] in
                while !Task.isCancelled {
                    let before = ContinuousClock.now
                    let pings = await a.pingsSent
                    let after = ContinuousClock.now
                    samples.withLock { $0.append((before, after, pings)) }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            task.withLock { $0 = sampling }
        }

        func stop() async {
            let task = task.withLock { $0 }
            task?.cancel()
            await task?.value
        }

        /// Stops sampling without waiting for the last sample: for a `defer`, so that a test
        /// that fails before `stop()` leaves nothing polling its session.
        func cancel() { task.withLock { $0 }?.cancel() }

        var total: Int {
            samples.withLock { s in (s.last?.pings ?? 0) - (s.first?.pings ?? 0) }
        }

        /// The most pings between two samples taken within `window`.
        func most(within window: Duration) -> Int {
            samples.withLock { s in
                var most = 0
                for i in s.indices {
                    for j in s.indices[i...] where s[j].after - s[i].before <= window {
                        most = max(most, s[j].pings - s[i].pings)
                    }
                }
                return most
            }
        }
    }

    /// Once every hold on A's connections has ended, however it ended, their pings stop: none
    /// for a second, while the connections stay open.
    static func expectPingsStopped(_ a: WarpSession) async throws {
        let before = await a.pingsSent
        try await Task.sleep(for: .seconds(1))
        let after = await a.pingsSent
        #expect(after == before)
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
    /// is told (upstream keeps its row "transferring" until it is). The failed hold no longer
    /// has its connection pinged.
    @Test func aHeldSendWhoseReceiverStopsReadingFails() async throws {
        let receipt = Receipt()
        try await Self.withOffer(stallLimit: .seconds(2)) { f in
            defer { receipt.gate.open(); receipt.hangUp.open() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilEnded("sender gave up", f.a, f.id)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .failed("The other device stopped taking data"))
            #expect(receipt.read < f.pieces)
            #expect(await f.a.pingsSent > 0)
            try await Self.expectPingsStopped(f.a)
            try await LoopbackTests.until("receiver told", timeout: 20) {
                await SendDrainTests.transfer(f.b, f.bid)?.state == .failed("The other device reported an error")
            }
            receipt.gate.open()
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome?.hasPrefix("error") == true)
        }
    }

    /// Upstream deletes what a transfer will overwrite before its app reads anything, and its
    /// gRPC gives no window back until then: a send that fit in the window waits, past
    /// `stallLimit`, and is finished once the receiver has read it.
    ///
    /// This one expects a send to succeed under a short `stallLimit`, which a pool stalled for
    /// that long in a full run could fail. So the receiver gives all its window back in one
    /// update once it has read everything (`Credits.atEnd`), which releases the hold at once:
    /// the limit counts only while the stream ends after the release, for 3 s.
    @Test func aReceiverThatBeginsToReadLateIsWaitedFor() async throws {
        let receipt = Receipt(startsAtOnce: false)
        try await Self.withOffer(stallLimit: .seconds(3)) { f in
            defer { receipt.openAll() }
            let call = Task { await Self.receive(f, userAgent: Self.upstream, credits: .atEnd, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            // More than twice the stall limit before its app takes anything.
            try await Task.sleep(for: .seconds(7))
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .transferring)
            #expect(receipt.read == 0)
            receipt.start.open()
            receipt.gate.open()
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .finished)
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
            #expect(receipt.read == f.pieces)
        }
    }

    /// A receiver that never begins to read: the send fails once `firstReadLimit` has passed,
    /// not `stallLimit`, and the receiver is told.
    @Test func aReceiverThatNeverBeginsToReadFailsAtTheFirstReadLimit() async throws {
        let receipt = Receipt(startsAtOnce: false)
        try await Self.withOffer(stallLimit: .seconds(1), firstReadLimit: .seconds(4)) { f in
            defer { receipt.openAll() }
            // The hold cannot begin before the call is made, however late polling sees it.
            let asked = ContinuousClock.now
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            try await SendDrainTests.untilEnded("sender gave up", f.a, f.id)
            // At the first read limit, not the stall limit.
            #expect(ContinuousClock.now - asked >= .seconds(4))
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .failed("The other device stopped taking data"))
            #expect(receipt.read == 0)
            try await LoopbackTests.until("receiver told", timeout: 20) {
                await SendDrainTests.transfer(f.b, f.bid)?.state == .failed("The other device reported an error")
            }
            receipt.openAll()
            await call.value
            #expect(receipt.outcome?.hasPrefix("error") == true)
        }
    }

    /// Compressed, a block of zeros is about 1 KiB on the wire and a whole MiB to the receiver's
    /// app: the settle after the release prices the last messages by what they carry
    /// uncompressed. Here about 16 KiB carry 16 MiB, 400 ms at `Delivery.perMiB`, where their
    /// wire bytes and count come to about 90 ms.
    ///
    /// Measured from when the receiver's app took the last piece: the hold released the
    /// trailers only after the credit that followed, and the settle began after the release,
    /// so a stalled pool can only make the interval longer. At least 15 of the 1 MiB blocks end
    /// within 16 KiB of the end.
    @Test func aCompressedSendSettlesForWhatItsLastPiecesCarry() async throws {
        let receipt = Receipt()
        let finishedAt = Mutex<ContinuousClock.Instant?>(nil)
        try await Self.withOffer(onSenderEvent: { event in
            if case .transfer(let t) = event, t.direction == .outgoing, t.state == .finished {
                finishedAt.withLock { $0 = $0 ?? .now }
            }
        }, compress: true, firstFile: 16 << 20, smallFiles: 0, prepare: { await $0.setDeliverySettle(.zero) }) { f in
            defer { receipt.openAll() }
            receipt.gate.open()
            let call = Task { await Self.receive(f, userAgent: Self.upstream, into: receipt) }
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            #expect(await SendDrainTests.transfer(f.a, f.id)?.state == .finished)
            #expect(receipt.read == f.pieces)
            let taken = try #require(receipt.lastTakenAt)
            let finished = try #require(finishedAt.withLock { $0 })
            #expect(finished - taken >= Delivery.perMiB * 15)
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
        }
    }

    /// Upstream runs its receives side by side on its one channel to the sender, and
    /// acknowledges every ping, which our server counts against the client's control frames.
    /// Held sends on one connection share its pings (`ConnectionPinger`): pinging for each of
    /// them, eight held sends had our server end the connection within seconds (GOAWAY,
    /// ENHANCE_YOUR_CALM), and every transfer on it failed. Once the holds have ended, the pings
    /// stop.
    @Test func heldSendsOnOneConnectionShareItsPings() async throws {
        try await Self.withOffers(8) { offers in
            let a = offers[0].a
            let standIn = try await SharedStandIn(offers[0])
            let receipts = offers.map { _ in Receipt() }
            defer {
                for r in receipts { r.openAll() }
                standIn.close()
            }
            let calls = zip(offers, receipts).map { f, r in Task { await standIn.receive(f, into: r) } }
            for f in offers { try await SendDrainTests.untilDelivering(a, f.id) }
            // Every send is held: its receiver's app has taken one piece, and waits.
            let samples = PingSamples(a)
            defer { samples.cancel() }
            try await Task.sleep(for: .seconds(9))
            for f in offers { #expect(await SendDrainTests.transfer(a, f.id)?.state == .transferring) }
            await samples.stop()
            for r in receipts { r.gate.open() }
            for f in offers {
                try await SendDrainTests.untilEnded("sender done", a, f.id)
                #expect(await SendDrainTests.transfer(a, f.id)?.state == .finished)
            }
            for call in calls { await call.value }
            for (f, r) in zip(offers, receipts) {
                #expect(r.outcome == "ok")
                #expect(r.read == f.pieces)
            }
            #expect(samples.total > 0)
            #expect(samples.most(within: .seconds(10)) <= ConnectionPinger.windowCap)
            try await Self.expectPingsStopped(a)
        }
    }

    /// Holds one after another on a connection share its budget: a fresh burst of pings for each
    /// would add up past the cap.
    @Test func backToBackHoldsShareTheirConnectionsPings() async throws {
        try await Self.withOffers(6) { offers in
            let a = offers[0].a
            let standIn = try await SharedStandIn(offers[0])
            defer { standIn.close() }
            let samples = PingSamples(a)
            defer { samples.cancel() }
            for f in offers {
                let receipt = Receipt()
                defer { receipt.openAll() }
                let call = Task { await standIn.receive(f, into: receipt) }
                try await SendDrainTests.untilDelivering(a, f.id)
                try await Task.sleep(for: .milliseconds(1500))
                receipt.gate.open()
                try await SendDrainTests.untilEnded("sender done", a, f.id)
                #expect(await SendDrainTests.transfer(a, f.id)?.state == .finished)
                await call.value
                #expect(receipt.outcome == "ok")
            }
            await samples.stop()
            #expect(samples.total > 0)
            #expect(samples.most(within: .seconds(10)) <= ConnectionPinger.windowCap)
            try await Self.expectPingsStopped(a)
        }
    }

    /// Our TLS server takes twice gRPC Swift's default of control frames from a client in 10 s,
    /// room for the acks of held sends' pings beside upstream's own pings and SETTINGS
    /// (`ServerConnections.controlFrameLimit`), and still ends the connection of a client that
    /// sends more. Counted here in empty SETTINGS frames, which the server's gRPC handler takes
    /// no notice of (pings would also meet its keepalive policy); the client's own first frames
    /// count too, a few at most.
    @Test func ourServersControlFrameLimitIsRaisedButBounded() async throws {
        let (a, downloads, port) = try LoopbackTests.makeSession("Uniform", compression: false)
        defer { try? FileManager.default.removeItem(at: downloads) }
        await a.start()
        /// A client that sends `count` SETTINGS frames at once, once its connection is up: what
        /// came of them, before the client itself hangs up.
        func probe(sending count: Int) async throws -> FrameProbe.Seen {
            let probe = FrameProbe()
            let transport = try PosixClient(
                target: resolvableTarget(IPAddress("127.0.0.1")!, port: port),
                transportSecurity: .tls { $0.serverCertificateVerification = .noVerification },
                config: Self.standInConfig(onConnection: { probe.attach($0) }))
            let handle = ClientHandle(transport: transport)
            defer { handle.close() }
            _ = try await WireWarp.Client(wrapping: handle.client).ping(WireCaller())
            probe.sendSettings(count)
            try await LoopbackTests.until("settings acknowledged or refused", timeout: 10) {
                probe.seen.acks >= count || probe.seen.closed
            }
            return probe.seen
        }
        do {
            let within = try await probe(sending: 300)
            #expect(within.acks == 300)
            #expect(within.goAway == nil)
            #expect(!within.closed)
            let beyond = try await probe(sending: 450)
            #expect(beyond.closed)
            #expect(beyond.goAway == .enhanceYourCalm)
            #expect(beyond.acks < 450)
        } catch {
            await a.stop()
            throw error
        }
        await a.stop()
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
            let call = Task { await Self.receive(f, userAgent: userAgent, credits: .none, into: receipt) }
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

    /// With compression, a 1 MiB block of zeros takes about 1 KiB on the wire, and the receiver's
    /// app writes all of it: a tail is priced by what it carries uncompressed when that is more.
    @Test func aCompressedTailCostsWhatItCarriesUncompressed() throws {
        var log = MessageLog()
        // Ten such blocks, then a folder, which carries nothing; told before any is written, as
        // a writer that ignores back-pressure does.
        for _ in 0..<10 { log.expect(payload: 1 << 20) }
        log.expect(payload: 0)
        log.scan(.byteBuffer(ByteBuffer(bytes: Self.framed(Array(repeating: 1024, count: 10) + [40]))))
        let tail = try #require(log.tail(within: 16 << 10))
        #expect(tail == (11, 10 << 20))
        #expect(Delivery.cost(messages: tail.messages, bytes: tail.bytes) == .milliseconds(5 * 11 + 25 * 10))
        // Only the messages in the window count.
        #expect(try #require(log.tail(within: 1029 + 45)) == (2, 1 << 20))
    }

    /// Uncompressed, a message is larger on the wire than what it carries (its path and the
    /// rest): the wire counts, as before.
    @Test func anUncompressedTailCostsItsWireBytes() throws {
        var log = MessageLog()
        for n in [2000, 3000] { log.expect(payload: UInt64(n)) }
        log.scan(.byteBuffer(ByteBuffer(bytes: Self.framed([2030, 3030]))))
        #expect(try #require(log.tail(within: .max)) == (2, 5070))
        #expect(try #require(log.tail(within: 3035)) == (1, 3035))
    }

    /// What the writer tells is matched to messages in order, however far ahead of them it is,
    /// and the log keeps no more than `capacity` messages.
    @Test func payloadsFollowTheirMessagesAcrossTheRing() throws {
        var log = MessageLog()
        let count = MessageLog.capacity + 3000
        // Message n carries n bytes; each is 5 bytes on the wire. Told in two runs, each ahead
        // of the messages written.
        for n in 0..<1500 { log.expect(payload: UInt64(n)) }
        log.scan(.byteBuffer(ByteBuffer(bytes: Self.framed(Array(repeating: 0, count: 1200)))))
        for n in 1500..<count { log.expect(payload: UInt64(n)) }
        for _ in 0..<((count - 1200) / 1000) {
            log.scan(.byteBuffer(ByteBuffer(bytes: Self.framed(Array(repeating: 0, count: 1000)))))
        }
        log.scan(.byteBuffer(ByteBuffer(bytes: Self.framed(Array(repeating: 0, count: (count - 1200) % 1000)))))
        #expect(log.messages == count)
        // The last ten.
        let last = UInt64(count - 10)..<UInt64(count)
        #expect(try #require(log.tail(within: 50)) == (10, last.reduce(0, +)))
        #expect(log.tail(within: .max) == nil)
    }

    @Test func aConnectionsPingsStayWellUnderOurServersLimit() {
        #expect(ConnectionPinger.windowCap == 48)
        #expect(ConnectionPinger.windowCap * 8 <= ServerConnections.controlFrameLimit.maxCount)
        #expect(ServerConnections.controlFrameLimit.window == .seconds(10))
    }
}

/// On a client's connection, between its HTTP/2 handler and gRPC's: writes SETTINGS frames, and
/// notes what the server answers (`Seen`).
final class FrameProbe: Sendable {
    struct Seen: Sendable {
        /// SETTINGS acknowledged since `sendSettings`.
        var acks = 0
        var goAway: HTTP2ErrorCode?
        /// Whether the connection has closed.
        var closed = false
    }

    private let state = Mutex((seen: Seen(), channel: (any Channel)?.none))
    var seen: Seen { state.withLock { $0.seen } }

    func attach(_ channel: any Channel) -> EventLoopFuture<Void> {
        state.withLock { $0.channel = channel }
        channel.closeFuture.whenComplete { [self] _ in state.withLock { $0.seen.closed = true } }
        return channel.eventLoop.makeCompletedFuture {
            let pipeline = channel.pipeline.syncOperations
            try pipeline.addHandler(Listener(self), position: .after(try pipeline.handler(type: NIOHTTP2Handler.self)))
        }
    }

    /// Writes `count` empty SETTINGS frames at once.
    func sendSettings(_ count: Int) {
        guard let channel = state.withLock({ $0.channel }) else { return }
        channel.eventLoop.execute { [self] in
            guard let context = try? channel.pipeline.syncOperations.context(handlerType: Listener.self) else { return }
            // Acks are counted on this loop too: from here on, only these frames' count.
            state.withLock { $0.seen.acks = 0 }
            for _ in 0..<count {
                context.write(NIOAny(HTTP2Frame(streamID: .rootStream, payload: .settings(.settings([])))), promise: nil)
            }
            context.flush()
        }
    }

    private final class Listener: ChannelInboundHandler {
        typealias InboundIn = HTTP2Frame
        private let probe: FrameProbe
        init(_ probe: FrameProbe) { self.probe = probe }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data).payload {
            case .settings(.ack): probe.state.withLock { $0.seen.acks += 1 }
            case .goAway(_, let code, _): probe.state.withLock { $0.seen.goAway = code }
            default: break
            }
            context.fireChannelRead(data)
        }
    }
}

/// Hands each of a shared stand-in's streams the `CreditWindow` its call names in a header
/// (`header`), once it writes its request headers.
final class CreditRouter: Sendable {
    static let header = "x-stand-in-call"
    private let windows = Mutex<[String: CreditWindow]>([:])

    func add(_ window: CreditWindow, as tag: String) { windows.withLock { $0[tag] = window } }

    func attach(_ channel: any Channel) -> EventLoopFuture<Void> {
        channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.addHandler(Tagger(self), position: .first)
        }
    }

    private final class Tagger: ChannelOutboundHandler {
        typealias OutboundIn = HTTP2Frame.FramePayload
        private let router: CreditRouter
        private var seen = false
        init(_ router: CreditRouter) { self.router = router }

        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            if !seen, case .headers(let headers) = unwrapOutboundIn(data) {
                seen = true
                if let tag = headers.headers.first(name: CreditRouter.header),
                   let window = router.windows.withLock({ $0[tag] }) {
                    _ = window.attach(context.channel)
                }
            }
            context.write(data, promise: promise)
        }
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
    func setFirstReadLimit(_ limit: Duration) { firstReadLimit = limit }
    /// The pings sent on the TLS server's open connections (`ConnectionPinger`).
    var pingsSent: Int { warpConnections?.pingsSent ?? 0 }
}
