// SPDX-License-Identifier: MPL-2.0

import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OutboxKit

/// A clock the test moves by hand.
final class TestClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)

    func now() -> ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(by duration: Duration) { instant.withLock { $0 = $0.advanced(by: duration) } }
}

/// Records what the gate writes, or fails on demand.
final class TestWriter: Sendable {
    private let state = Mutex<(written: [OutboxJob], failing: Bool)>(([], false))

    var written: [OutboxJob] { state.withLock { $0.written } }
    func fail(_ failing: Bool) { state.withLock { $0.failing = failing } }

    func write(_ job: OutboxJob) throws {
        try state.withLock { state in
            if state.failing { throw OutboxError.movedAway(job.id) }
            state.written.append(job)
        }
    }
}

@Suite struct FileSendGateTests {
    static let key: UInt64 = 1_234_567
    let clock = TestClock()
    let writer = TestWriter()
    let job = filesJob(UUID(), [.init(name: "a.jpg", bytes: 3)])

    func gate() -> FileSendGate {
        let writer = writer, clock = clock
        return FileSendGate(boot: "BOOT-A", frozenAfter: DirectFileLimits.leaseLive, clock: { clock.now() },
                            write: { try writer.write($0) })
    }

    func offered() -> FileSendGate {
        let gate = gate()
        #expect(gate.startConnecting())
        #expect(gate.offering(Self.key, job: job))
        return gate
    }

    func pulling() -> FileSendGate {
        let gate = offered()
        #expect(gate.startPull())
        return gate
    }

    // MARK: Expiry by stage

    @Test func expiryInEachStage() {
        let preparing = gate()
        #expect(preparing.expire() == .new)
        #expect(!preparing.startConnecting())

        let connecting = gate()
        #expect(connecting.startConnecting())
        #expect(connecting.expire() == .new)
        #expect(!connecting.offering(Self.key, job: job))
        #expect(writer.written.isEmpty)   // no offer recorded, so none may go out

        let offered = offered()
        #expect(offered.expire() == .new)
        #expect(!offered.startPull())

        let pulled = pulling()
        #expect(pulled.expire() == .reached(allWritten: false, stopped: false))

        let written = pulling()
        written.markAllWritten()
        #expect(written.expire() == .reached(allWritten: true, stopped: false))
        #expect(written.stage == .settled(.reached(allWritten: true, stopped: false)))
    }

    // MARK: When the pull may not start

    @Test func startPullIsFalseAfterAWithdraw() {
        let gate = offered()
        #expect(gate.withdraw(.handOff) == .new)
        #expect(!gate.startPull())
        #expect(gate.stage == .settled(.new))
        #expect(writer.written.map(\.lastKnownState) == [.waiting])   // transferring never written
    }

    @Test func startPullIsFalseAfterAnExpiry() {
        let gate = offered()
        gate.expire()
        #expect(!gate.startPull())
        #expect(writer.written.map(\.lastKnownState) == [.waiting])
    }

    /// A tick gap means the sheet was frozen: the pull is refused and the gate expires.
    @Test func startPullIsFalseAfterATickGap() {
        let gate = offered()
        #expect(gate.tick() == nil)
        clock.advance(by: .seconds(6) + .milliseconds(1))
        #expect(!gate.startPull())
        #expect(gate.stage == .settled(.new))
        #expect(gate.tick() == nil)   // already settled: nothing new to report
    }

    @Test func aGapOfExactlySixSecondsIsNotFrozen() {
        let gate = offered()
        clock.advance(by: .seconds(6))
        #expect(gate.startPull())
    }

    @Test func tickReportsAFreezeOnce() {
        let gate = offered()
        for _ in 0..<5 {
            clock.advance(by: .seconds(2))
            #expect(gate.tick() == nil)
        }
        clock.advance(by: .seconds(40))
        #expect(gate.tick() == .new)
        #expect(!gate.startPull())
        #expect(gate.expire() == .new)
    }

    @Test func aFreezeWhilePullingIsReached() {
        let gate = pulling()
        clock.advance(by: .seconds(30))
        #expect(gate.tick() == .reached(allWritten: false, stopped: false))
    }

    /// The tick's clock starts with the session, not when the gate was made.
    @Test func connectingRestartsTheTickClock() {
        let gate = gate()
        clock.advance(by: .seconds(30))
        #expect(gate.startConnecting())
        #expect(gate.offering(Self.key, job: job))
        #expect(gate.startPull())
    }

    /// The app took the job over: the write fails, nothing is pulled, and the outcome is new.
    @Test func startPullIsFalseOnceTheFolderHasMoved() {
        let gate = offered()
        writer.fail(true)
        #expect(!gate.startPull())
        #expect(gate.stage == .settled(.new))
    }

    @Test func anOfferThatCannotBeRecordedIsNotMade() {
        let gate = gate()
        #expect(gate.startConnecting())
        writer.fail(true)
        #expect(!gate.offering(Self.key, job: job))
        #expect(gate.stage == .settled(.new))
        #expect(gate.job == nil)
    }

    @Test func whatTheGateWrites() {
        let gate = pulling()
        let written = writer.written
        #expect(written.count == 2)
        #expect(written[0].lastKnownState == .waiting)
        #expect(written[0].offer == .init(key: Self.key, boot: "BOOT-A"))
        #expect(!written[0].reachedTransfer)
        #expect(written[1].lastKnownState == .transferring)
        #expect(written[1].reachedTransfer)
        #expect(written[1].offer == written[0].offer)
        #expect(gate.job == written[1])
        #expect(gate.stage == .pulling(key: Self.key))
    }

    @Test func onePullPerOffer() {
        let gate = pulling()
        #expect(!gate.startPull())
        #expect(writer.written.count == 2)
    }

    @Test func noPullBeforeTheOffer() {
        let gate = gate()
        #expect(!gate.startPull())
        #expect(gate.startConnecting())
        #expect(!gate.startPull())
        #expect(gate.stage == .connecting)
    }

    // MARK: Withdraw

    @Test func withdrawIsNilWhilePulling() {
        let gate = pulling()
        #expect(gate.withdraw(.handOff) == nil)
        #expect(gate.withdraw(.cancel) == nil)
        #expect(gate.stage == .pulling(key: Self.key))
        #expect(gate.settle(.sent) == .sent)
    }

    @Test func cancelBeforeThePullDiscards() {
        let gate = offered()
        #expect(gate.withdraw(.cancel) == .discarded)
        #expect(gate.expire() == .discarded)
        // The same afterwards, whatever is asked: the first outcome stands.
        #expect(gate.withdraw(.handOff) == .discarded)
    }

    /// Cancel and a hand-off are chosen at the withdrawal and cannot be turned into each other by
    /// a later settle: a cancelled share is never handed to the app, nor a handed-off one dropped.
    @Test func aWithdrawalKeepsItsReason() {
        let cancelled = offered()
        #expect(cancelled.withdraw(.cancel) == .discarded)
        #expect(cancelled.settle(.new) == .discarded)
        guard case .discard(let job) = SheetPolicy.settlement(of: cancelled.job!, after: .discarded) else {
            Issue.record("not discarded"); return
        }
        #expect(job.lastKnownState.isFinal)

        let handedOff = offered()
        #expect(handedOff.withdraw(.handOff) == .new)
        #expect(handedOff.settle(.discarded) == .new)
    }

    @Test func withdrawBeforeTheOffer() {
        let gate = gate()
        #expect(gate.startConnecting())
        #expect(gate.withdraw(.handOff) == .new)
        #expect(!gate.offering(Self.key, job: job))
        #expect(gate.stage == .settled(.new))
    }

    /// After a pull has ended, withdrawing changes nothing and returns how it ended.
    @Test func withdrawAfterAPullEndedReturnsItsEnding() {
        let gate = pulling()
        gate.settle(.sent)
        #expect(gate.withdraw(.cancel) == .sent)
        let cut = pulling()
        cut.expire()
        #expect(cut.withdraw(.handOff) == .reached(allWritten: false, stopped: false))
    }

    // MARK: The first outcome stands

    @Test func theFirstOutcomeStands() async {
        let gate = offered()
        #expect(gate.settle(.declined) == .declined)
        #expect(gate.expire() == .declined)
        #expect(gate.settle(.sent) == .declined)
        #expect(gate.withdraw(.handOff) == .declined)
        #expect(!gate.startPull())
        #expect(await gate.outcome() == .declined)
    }

    /// Pulling never goes back, so `reachedTransfer` is never cleared.
    @Test func aPullIsNeverForgotten() {
        let new = pulling()
        #expect(new.settle(.new) == .reached(allWritten: false, stopped: false))
        let declined = pulling()
        declined.markAllWritten()
        #expect(declined.settle(.declined) == .reached(allWritten: true, stopped: false))
        let cancelled = pulling()
        #expect(cancelled.settle(.discarded) == .reached(allWritten: false, stopped: true))
        let stopped = pulling()
        #expect(stopped.settle(.reached(allWritten: false, stopped: true)) == .reached(allWritten: false, stopped: true))
    }

    /// Without a pull "sent" cannot be true; the share is kept for a tap rather than dropped.
    @Test func sentWithoutAPullIsKeptForATap() {
        let gate = offered()
        #expect(gate.settle(.sent) == .reached(allWritten: true, stopped: false))
    }

    @Test func declinedBeforeAnOfferIsNew() {
        let gate = gate()
        #expect(gate.settle(.declined) == .new)
        let connecting = self.gate()
        #expect(connecting.startConnecting())
        #expect(connecting.settle(.declined) == .new)
    }

    @Test func waitersGetTheOutcome() async {
        let gate = offered()
        async let first = gate.outcome()
        async let second = gate.outcome()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(gate.startPull())
        gate.settle(.sent)
        #expect(await first == .sent)
        #expect(await second == .sent)
    }

    @Test func aTickThatExpiresWakesTheWaiters() async {
        let gate = offered()
        async let outcome = gate.outcome()
        try? await Task.sleep(for: .milliseconds(50))
        clock.advance(by: .seconds(7))
        #expect(gate.tick() == .new)
        #expect(await outcome == .new)
    }

    // MARK: The user's Stop

    /// Once the user has stopped the pull, whatever cuts it keeps it as stopped: a late tick (the
    /// sheet was frozen during the stop), an expiry, the stop's own `new`, a failure or the
    /// receiver's cancel.
    @Test func whateverCutsAPullTheUserStoppedKeepsItStopped() {
        let frozen = pulling()
        #expect(frozen.markUserStopped())
        clock.advance(by: .seconds(30))
        #expect(frozen.tick() == .reached(allWritten: false, stopped: true))
        #expect(frozen.stage == .settled(.reached(allWritten: false, stopped: true)))

        let expired = pulling()
        expired.markAllWritten()
        #expect(expired.markUserStopped())
        #expect(expired.expire() == .reached(allWritten: true, stopped: true))

        let cut = pulling()
        #expect(cut.markUserStopped())
        #expect(cut.settle(.new) == .reached(allWritten: false, stopped: true))

        let declined = pulling()
        #expect(declined.markUserStopped())
        #expect(declined.settle(.declined) == .reached(allWritten: false, stopped: true))
    }

    /// An ending the pull reached before the Stop could cut it stands: delivered, or finished
    /// without the receiver's confirmation.
    @Test func aPullThatEndedFirstIsKeptAsItEnded() {
        let sent = pulling()
        #expect(sent.markUserStopped())
        #expect(sent.settle(.sent) == .sent)

        let unconfirmed = pulling()
        #expect(unconfirmed.markUserStopped())
        let ended = FileSendGate.Outcome.reached(allWritten: true, stopped: false)
        #expect(unconfirmed.settle(ended) == ended)
    }

    /// A Stop is recorded only while pulling: before the pull the offer is withdrawn instead, and
    /// once the share is settled the first outcome stands.
    @Test func aStopIsRecordedOnlyWhilePulling() {
        let offered = offered()
        #expect(!offered.markUserStopped())
        #expect(offered.startPull())
        #expect(offered.expire() == .reached(allWritten: false, stopped: false))

        let settled = pulling()
        clock.advance(by: .seconds(30))
        #expect(settled.tick() == .reached(allWritten: false, stopped: false))
        #expect(!settled.markUserStopped())
        #expect(settled.expire() == .reached(allWritten: false, stopped: false))
    }

    // MARK: The race

    /// The receiver's Accept against Continue: exactly one wins, every time. Two threads of their
    /// own meet at a barrier before each round, so every round is a real race. The clock stands
    /// still, so no round turns into an expiry however slow the machine is.
    @Test func startPullAgainstWithdrawHasExactlyOneWinner() {
        let rounds = 10_000
        let job = job
        let start = ContinuousClock.now
        let gates = (0..<rounds).map { _ in
            let gate = FileSendGate(boot: "B", frozenAfter: .seconds(6), clock: { start }, write: { _ in })
            _ = gate.startConnecting()
            _ = gate.offering(1, job: job)
            return gate
        }
        let barrier = SpinBarrier()
        let results = Mutex<[[Bool]]>([[], []])
        let done = DispatchGroup()
        for side in 0..<2 {
            done.enter()
            Thread {
                var won: [Bool] = []
                won.reserveCapacity(rounds)
                for round in 0..<rounds {
                    barrier.meet(round: round, parties: 2)
                    won.append(side == 0 ? gates[round].startPull() : gates[round].withdraw(.handOff) != nil)
                }
                results.withLock { $0[side] = won }
                done.leave()
            }.start()
        }
        done.wait()
        let (pulls, withdrawals) = results.withLock { ($0[0], $0[1]) }
        var pulled = 0
        var disagreements = 0
        for round in 0..<rounds {
            if pulls[round] { pulled += 1 }
            let stageAgrees = pulls[round] ? gates[round].stage == .pulling(key: 1) : gates[round].stage == .settled(.new)
            if pulls[round] == withdrawals[round] || !stageAgrees { disagreements += 1 }
        }
        #expect(disagreements == 0)
        // Both orders happened, so the race was real.
        #expect(pulled > 0 && pulled < rounds, "pulled \(pulled) of \(rounds)")
    }
}

/// The gate against a real outbox: what it writes into sheet/<job>, and what happens once the
/// app has taken the job over.
@Suite struct FileSendGateOutboxTests {
    @Test func theGateRecordsThePullBeforeSayingYes() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try heldJob(outbox)
        let gate = FileSendGate(outbox: outbox, boot: "BOOT-A")
        #expect(gate.startConnecting())
        #expect(gate.offering(42, job: job))
        let waiting = try outbox.readJob(job.id, in: .sheet)
        #expect(waiting.lastKnownState == .waiting && waiting.offer == .init(key: 42, boot: "BOOT-A"))
        #expect(gate.startPull())
        let pulled = try outbox.readJob(job.id, in: .sheet)
        #expect(pulled.lastKnownState == .transferring && pulled.reachedTransfer)
        #expect(sheetTemporaries(outbox).isEmpty)
    }

    @Test func afterATakeoverNoPullStarts() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try heldJob(outbox)
        let gate = FileSendGate(outbox: outbox)
        #expect(gate.startConnecting())
        #expect(gate.offering(42, job: job))
        let before = entries(outbox.jobURL(job.id, in: .sheet))
        #expect(try outbox.takeOver(job.id))

        #expect(!gate.startPull())
        #expect(gate.stage == .settled(.new))
        // Nothing reached the moved folder from the refused write: the same files, job.json as it was.
        let taken = outbox.takeoverURL(job.id)
        #expect(entries(taken) == before)
        #expect(try outbox.readJob(at: taken).lastKnownState == .waiting)
        #expect(sheetTemporaries(outbox).isEmpty)
    }

    /// The folder moves while the gate's write runs, after its rename: the rename may have landed
    /// after the app read job.json, so the pull is refused although job.json says pulled.
    @Test func aWriteThatMayHaveLandedAfterTheMoveIsRefused() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try heldJob(outbox)
        let moved = Mutex(false)
        let gate = FileSendGate(boot: "BOOT-A", frozenAfter: .seconds(6), clock: { ContinuousClock.now },
                                write: { written in
                                    try outbox.writeSheetJob(written, afterRename: {
                                        guard written.reachedTransfer else { return }
                                        moved.withLock { $0 = (try? outbox.takeOver(job.id)) == true }
                                    })
                                })
        #expect(gate.startConnecting())
        #expect(gate.offering(5, job: job))
        #expect(!gate.startPull())
        #expect(moved.withLock { $0 })
        #expect(gate.stage == .settled(.new))
        #expect(sheetTemporaries(outbox).isEmpty)
    }
}

/// Stages a complete job and holds it in sheet/.
func heldJob(_ outbox: Outbox, names: [String] = ["a.txt"]) throws -> OutboxJob {
    let job = try stageComplete(outbox, names: names)
    try outbox.hold(job.id)
    return job
}

/// The job.json temporaries at the top of sheet/.
func sheetTemporaries(_ outbox: Outbox) -> [String] {
    entries(outbox.url(of: .sheet)).filter { $0.hasPrefix(".") }
}
