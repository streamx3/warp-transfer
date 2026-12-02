// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import WarpCore

/// A sender used to report a transfer finished once its last piece was handed to gRPC, while
/// much of the file could still be in flight, and `stop()` then cut what was left. The iOS share
/// extension stops its session at that moment; seen live on 2026-12-01, the receiver lost the
/// end of a 200 MB file.
///
/// The receiver here is our own session, which reads on after a GOAWAY. Upstream cancels the
/// call instead, losing what its app had not read yet (`WarpSession.deliverySettle`): only a
/// live upstream peer shows that.
@Suite(.serialized) struct SendDrainTests {
    struct Pair {
        let a: WarpSession, b: WarpSession, bDownloads: URL
        let id: TransferID, bid: TransferID
        let payload: Data
    }

    /// A receiver that takes nothing more; stopping its session ends the wait.
    static let stall: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(3600)) }

    /// A sends `size` random bytes in 64 KiB pieces to B, which accepts at once. `prepare` sets
    /// either side's hooks before the offer. However `body` ends, both sessions stop and their
    /// files go.
    static func withSend(_ size: Int, onSenderEvent: (@Sendable (WarpEvent) -> Void)? = nil,
                         prepare: (WarpSession, WarpSession) async -> Void = { _, _ in },
                         _ body: (Pair) async throws -> Void) async throws {
        let (a, aDownloads, _) = try LoopbackTests.makeSession("Sierra", compression: false, onEvent: onSenderEvent)
        let (b, bDownloads, bPort) = try LoopbackTests.makeSession("Tango", autoAccept: true, compression: false)
        let src = try Scratch()
        defer {
            for folder in [aDownloads, bDownloads, src.root] { try? FileManager.default.removeItem(at: folder) }
        }
        do {
            var config = await a.currentConfiguration()
            config.blockSize = 64 << 10
            await a.update(configuration: config)
            await prepare(a, b)
            try await LoopbackTests.connectPair(a, b, bPort: bPort)
            var payload = Data(count: size)
            payload.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            try src.write("big.bin", payload)
            let id = try await a.send([src.url("big.bin")], to: b.connectID)
            // The receiver names the other side.
            try await body(Pair(a: a, b: b, bDownloads: bDownloads, id: id,
                                bid: TransferID(peer: a.connectID, key: id.key), payload: payload))
        } catch {
            await a.stop()
            await b.stop()
            throw error
        }
        await a.stop()
        await b.stop()
    }

    static func transfer(_ s: WarpSession, _ id: TransferID) async -> TransferSnapshot? {
        await s.transfers().first { $0.id == id }
    }

    /// Every piece written and handed to gRPC, not yet delivered.
    static func untilDelivering(_ s: WarpSession, _ id: TransferID) async throws {
        try await LoopbackTests.until("every piece written", timeout: 20) { await s.isDelivering(id) }
    }

    static func untilEnded(_ what: String, _ s: WarpSession, _ id: TransferID) async throws {
        try await LoopbackTests.until(what, timeout: 20) {
            await transfer(s, id).map { !$0.state.isActive } ?? false
        }
    }

    /// Stops `s` in a task of its own and waits, for about `seconds` of polling, until it has
    /// stopped: counted in rounds, which a stalled pool cannot run out (`LoopbackTests.until`).
    static func stop(_ s: WarpSession, within seconds: Double) async throws {
        Task { await s.stop() }
        try await LoopbackTests.until("stopped", timeout: seconds) {
            guard await !s.isStopping else { return false }
            return await !s.isRunning
        }
    }

    @Test func stopRightAfterFinishedDeliversEverything() async throws {
        let sent = Gate()
        try await Self.withSend(16 << 20, onSenderEvent: { event in
            if case .transfer(let t) = event, t.direction == .outgoing, !t.state.isActive { sent.open() }
        }, prepare: { a, b in
            // Everything is written at once, and B takes at least 5 s to read it (20 ms a piece):
            // past the 2 s `deliverySettle` and the 2 s a stopping server allows its streams.
            await a.setIgnoresBackPressure(true)
            await b.setAfterPiece { try await Task.sleep(for: .milliseconds(20)) }
        }) { p in
            await sent.wait()
            #expect(await Self.transfer(p.a, p.id)?.state == .finished)
            // What the share extension does.
            await p.a.stop()
            // And it stayed up for B's app to read what B's TCP stack had acknowledged.
            let delivered = try #require(await p.a.lastDelivery)
            let settle = await p.a.deliverySettle
            #expect(ContinuousClock.now - delivered >= settle)

            try await Self.untilEnded("receiver done", p.b, p.bid)
            #expect(await Self.transfer(p.b, p.bid)?.state == .finished)
            #expect(try Data(contentsOf: p.bDownloads.appendingPathComponent("big.bin")) == p.payload)
        }
    }

    /// A stop that comes while a send is delivering waits for it, and the receiver gets it all.
    @Test func stopWhileDeliveringLetsItFinish() async throws {
        let held = Gate()
        try await Self.withSend(16 << 20, prepare: { a, b in
            // More than B takes in while held (its 8 MiB window and some messages): the stream
            // cannot end before B reads on.
            await a.setIgnoresBackPressure(true)
            await a.setDrainTimeout(.seconds(25))
            await b.setAfterPiece { await held.wait() }
        }) { p in
            defer { held.open() }
            try await Self.untilDelivering(p.a, p.id)
            let stopped = Task { await p.a.stop() }
            try await LoopbackTests.until("stopping", timeout: 20) { await p.a.isStopping }
            #expect(await Self.transfer(p.a, p.id)?.state == .transferring)
            held.open()
            await stopped.value
            #expect(await Self.transfer(p.a, p.id)?.state == .finished)

            try await Self.untilEnded("receiver done", p.b, p.bid)
            #expect(await Self.transfer(p.b, p.bid)?.state == .finished)
            #expect(try Data(contentsOf: p.bDownloads.appendingPathComponent("big.bin")) == p.payload)
        }
    }

    /// While a stop waits for a delivery, a `start()` waits for it to end rather than finding the
    /// session still running, and neither side can begin anything that nothing would end.
    @Test func aDrainingStopHoldsOffStartsAndNewWork() async throws {
        let held = Gate()
        let note = try Scratch()
        defer { try? FileManager.default.removeItem(at: note.root) }
        try note.write("note.txt", Data("hi".utf8))
        try await Self.withSend(16 << 20, prepare: { a, b in
            await a.setIgnoresBackPressure(true)
            await a.setDrainTimeout(.seconds(25))
            await b.setAfterPiece { await held.wait() }
        }) { p in
            defer { held.open() }
            try await Self.untilDelivering(p.a, p.id)
            let stopped = Task { await p.a.stop() }
            try await LoopbackTests.until("stopping", timeout: 20) { await p.a.isStopping }
            let started = Task { await p.a.start() }
            await #expect(throws: WarpError.self) { try await p.a.send([note.url("note.txt")], to: p.b.connectID) }
            await #expect(throws: WarpError.self) { try await p.b.send([note.url("note.txt")], to: p.a.connectID) }
            held.open()
            await stopped.value
            await started.value
            #expect(await Self.transfer(p.a, p.id)?.state == .finished)
            #expect(await p.a.isRunning)
        }
    }

    /// The receiver takes nothing more: `stop()` waits `drainTimeout` for the delivery, then
    /// cuts it, and the send fails rather than passing for finished.
    @Test func stopGivesUpOnAStalledReceiverAfterTheDrainTimeout() async throws {
        try await Self.withSend(24 << 20, prepare: { a, b in
            await a.setIgnoresBackPressure(true)
            await a.setDrainTimeout(.seconds(1))
            await b.setAfterPiece(Self.stall)
        }) { p in
            try await Self.untilDelivering(p.a, p.id)
            let started = ContinuousClock.now
            // Well before the stall check (30 s), which would fail it in other words.
            try await Self.stop(p.a, within: 12)
            #expect(ContinuousClock.now - started >= .seconds(1))
            #expect(await Self.transfer(p.a, p.id)?.state
                    == .failed("Stopped before the other device confirmed it had all of it"))
        }
    }

    /// A delivery whose connection moves nothing for `stallLimit` fails without any stop, and
    /// the receiver hears of it.
    @Test func aStalledDeliveryFails() async throws {
        try await Self.withSend(24 << 20, prepare: { a, b in
            await a.setIgnoresBackPressure(true)
            await a.setStallLimit(.seconds(2))
            await b.setAfterPiece(Self.stall)
        }) { p in
            try await Self.untilEnded("sender gave up", p.a, p.id)
            #expect(await Self.transfer(p.a, p.id)?.state == .failed("The other device stopped taking data"))
            // StopTransfer: upstream keeps its row "transferring" until it gets one.
            try await LoopbackTests.until("receiver told", timeout: 20) {
                await Self.transfer(p.b, p.bid)?.state == .failed("The other device reported an error")
            }
        }
    }

    /// Delivered as soon as it is written: not when the stall check or a keepalive decides.
    @Test func aSmallSendFinishesPromptly() async throws {
        try await Self.withSend(100_000) { p in
            try await Self.untilEnded("sender done", p.a, p.id)
            #expect(await Self.transfer(p.a, p.id)?.state == .finished)
            #expect(await Self.transfer(p.a, p.id)?.bytesTransferred == 100_000)
            try await Self.untilEnded("receiver done", p.b, p.bid)
            #expect(try Data(contentsOf: p.bDownloads.appendingPathComponent("big.bin")) == p.payload)
        }
    }

    /// A send still writing when the session stops fails at once, and `stop()` waits for it only
    /// the servers' 2 s grace. Its receiver has stalled, so the stream, with data still queued,
    /// holds the graceful shutdown until that grace ends.
    @Test func stopDuringAnUnfinishedSendFailsItPromptly() async throws {
        // 2 ms a piece: 64 MiB take at least two seconds to write. B takes only its window, so
        // the sender cannot finish anyway.
        try await Self.withSend(64 << 20, prepare: { a, b in
            await a.setAfterPiece { try await Task.sleep(for: .milliseconds(2)) }
            await b.setAfterPiece(Self.stall)
        }) { p in
            // Until B's flow control holds the sender up: no progress for a second.
            var last: UInt64 = 0, still = 0
            try await LoopbackTests.until("sender held up", timeout: 20) {
                let now = await Self.transfer(p.a, p.id)?.bytesTransferred ?? 0
                still = now > 0 && now == last ? still + 1 : 0
                last = now
                return still >= 10
            }
            #expect(await Self.transfer(p.a, p.id)?.state == .transferring)
            // The grace, not the peer's keepalive (15 s).
            try await Self.stop(p.a, within: 12)
            #expect(await Self.transfer(p.a, p.id)?.state == .failed("Stopped"))
        }
    }
}

extension WarpSession {
    func setAfterPiece(_ hook: @escaping @Sendable () async throws -> Void) { afterPiece = hook }
    func setIgnoresBackPressure(_ on: Bool) { ignoresBackPressure = on }
    func setDrainTimeout(_ limit: Duration) { drainTimeout = limit }
    func setStallLimit(_ limit: Duration) { stallLimit = limit }
    /// Every piece written, not yet delivered (`TransferRecord.delivery`).
    func isDelivering(_ id: TransferID) -> Bool { transferTable[id]?.delivery != nil }
    var isStopping: Bool { stopping }
    var isRunning: Bool { if case .running = status { true } else { false } }
}
