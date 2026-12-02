// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct SheetPolicyTests {
    static let boot = "BOOT-A"
    static let key: UInt64 = 77

    static func job(_ state: OutboxJob.State, reached: Bool = false, offered: Bool = true,
                    lastError: String? = nil) -> OutboxJob {
        OutboxJob(createdAt: t0, target: .init(peer: "THINKBOOK-1", title: "thinkbook", address: "192.168.1.54"),
                  payload: .files([.init(name: "a.jpg", bytes: 3)]), compress: false,
                  offer: offered ? .init(key: key, boot: boot) : nil, lastKnownState: state, lastError: lastError,
                  reachedTransfer: reached)
    }

    // MARK: decide

    struct Case: Sendable, CustomTestStringConvertible {
        var job: OutboxJob
        var sent = false
        var expected: Expected
        var testDescription: String {
            "\(job.lastKnownState)\(job.reachedTransfer ? "+reached" : "")\(sent ? " sent" : "") -> \(expected)"
        }
    }

    enum Expected: Sendable, Equatable {
        case discard
        case fresh
        case reached(OutboxJob.State, String)
    }

    /// Each shape the sheet leaves in sheet/, with no lease holding it.
    static let stages: [Case] = [
        Case(job: job(.new, offered: false), expected: .fresh),                    // held, never offered
        Case(job: job(.waiting), expected: .fresh),                                // offered, not pulled
        Case(job: job(.new), expected: .fresh),                                    // settled new, hand-off failed
        Case(job: job(.failed), expected: .fresh),                                 // failed before any pull
        Case(job: job(.transferring, reached: true),                               // killed mid-pull
             expected: .reached(.failed, SheetPolicy.unconfirmedError)),
        Case(job: job(.transferring),                                              // flag not yet written
             expected: .reached(.failed, SheetPolicy.unconfirmedError)),
        Case(job: job(.failed, reached: true, lastError: SheetPolicy.notCompletedError),
             expected: .reached(.failed, SheetPolicy.notCompletedError)),         // settled, hand-off failed
        Case(job: job(.stopped, reached: true, lastError: SheetPolicy.notCompletedError),
             expected: .reached(.stopped, SheetPolicy.notCompletedError)),
        Case(job: job(.stopped), expected: .reached(.stopped, SheetPolicy.unconfirmedError)),
        Case(job: job(.waiting, reached: true), expected: .reached(.failed, SheetPolicy.unconfirmedError)),
        Case(job: job(.finished, reached: true), expected: .discard),              // delivered, not yet removed
        Case(job: job(.declined), expected: .discard),
        Case(job: job(.waiting), sent: true, expected: .discard),                  // a SentFiles record wins
        Case(job: job(.transferring, reached: true), sent: true, expected: .discard),
    ]

    @Test(arguments: stages)
    func eachStage(_ c: Case) {
        let decision = SheetPolicy.decide(job: c.job, lease: nil, sentRecord: c.sent, currentBoot: Self.boot, now: t0)
        switch c.expected {
        case .discard:
            #expect(decision == .discard)
        case .fresh:
            var fresh = c.job
            fresh.lastKnownState = .new
            fresh.offer = nil
            fresh.lastError = nil
            #expect(decision == .takeOver(fresh))
        case .reached(let state, let error):
            var cut = c.job
            cut.lastKnownState = state
            cut.reachedTransfer = true
            cut.lastError = error
            #expect(decision == .takeOver(cut))
        }
    }

    @Test func theThirtySecondEdge() {
        let job = Self.job(.waiting)
        let lease = SheetLease(job: job.id, stage: .waiting, renewedAt: t0, boot: Self.boot)
        func decide(at now: Date) -> SheetDecision {
            SheetPolicy.decide(job: job, lease: lease, sentRecord: false, currentBoot: Self.boot, now: now)
        }
        #expect(decide(at: t0) == .keep)
        #expect(decide(at: t0 + 7) == .keep)      // not live, but not yet given up
        #expect(decide(at: t0 + 29) == .keep)
        guard case .takeOver = decide(at: t0 + 30) else { Issue.record("not taken over at 30 s"); return }
    }

    @Test func anotherBootOrAnotherJobDoesNotHold() {
        let job = Self.job(.waiting)
        let otherBoot = SheetLease(job: job.id, renewedAt: t0, boot: "BOOT-B")
        let otherJob = SheetLease(job: UUID(), renewedAt: t0, boot: Self.boot)
        for lease in [otherBoot, otherJob] {
            guard case .takeOver = SheetPolicy.decide(job: job, lease: lease, sentRecord: false,
                                                      currentBoot: Self.boot, now: t0) else {
                Issue.record("kept under \(lease)")
                continue
            }
        }
    }

    @Test func aHeldJobIsKeptEvenIfRecordedAsSent() {
        // The sheet is still settling; it removes the job itself.
        let job = Self.job(.finished, reached: true)
        let lease = SheetLease(job: job.id, stage: .settling, renewedAt: t0, boot: Self.boot)
        #expect(SheetPolicy.decide(job: job, lease: lease, sentRecord: true, currentBoot: Self.boot, now: t0) == .keep)
    }

    // MARK: The sheet's own settlement

    @Test func settlementShapes() {
        let waiting = Self.job(.waiting)
        let transferring = Self.job(.transferring, reached: true)
        var pulled = transferring

        guard case .sent(let finished) = SheetPolicy.settlement(of: pulled, after: .sent) else {
            Issue.record("sent"); return
        }
        #expect(finished.lastKnownState == .finished)

        guard case .declined(let declined) = SheetPolicy.settlement(of: waiting, after: .declined) else {
            Issue.record("declined"); return
        }
        #expect(declined.lastKnownState == .declined)

        // Cancel: written in a final state before the removal, so a takeover in between removes
        // it rather than sends it.
        var cancelled = waiting
        cancelled.lastKnownState = .declined
        #expect(SheetPolicy.settlement(of: waiting, after: .discarded) == .discard(cancelled))
        #expect(SheetPolicy.takenOver(cancelled, sentRecord: false) == .discard)

        var fresh = waiting
        fresh.lastKnownState = .new
        fresh.offer = nil
        #expect(SheetPolicy.settlement(of: waiting, after: .new) == .handOff(fresh))

        pulled.lastKnownState = .failed
        pulled.lastError = SheetPolicy.notCompletedError
        #expect(SheetPolicy.settlement(of: transferring,
                                       after: .reached(allWritten: false, stopped: false)) == .handOff(pulled))
        pulled.lastError = SheetPolicy.unconfirmedError
        #expect(SheetPolicy.settlement(of: transferring,
                                       after: .reached(allWritten: true, stopped: false)) == .handOff(pulled))
        pulled.lastKnownState = .stopped
        #expect(SheetPolicy.settlement(of: transferring,
                                       after: .reached(allWritten: true, stopped: true)) == .handOff(pulled))
    }

    /// A job.json that records a pull is never handed off as new.
    @Test func settlementNeverForgetsAPull() {
        guard case .handOff(let job) = SheetPolicy.settlement(of: Self.job(.transferring, reached: true), after: .new) else {
            Issue.record("not handed off"); return
        }
        #expect(job.reachedTransfer && job.lastKnownState == .failed)
    }

    // MARK: ReofferPolicy on the handed-off shapes

    static func handedOff(_ job: OutboxJob, after outcome: FileSendGate.Outcome) -> OutboxJob? {
        if case .handOff(let job) = SheetPolicy.settlement(of: job, after: outcome) { return job }
        return nil
    }

    static func takenOver(_ job: OutboxJob) -> OutboxJob? {
        if case .takeOver(let job) = SheetPolicy.takenOver(job, sentRecord: false) { return job }
        return nil
    }

    /// Nothing pulled: the app offers it by itself, under a new key, even in the same boot.
    @Test func newWithNoKeyIsOfferedUnderANewKey() throws {
        let shapes = [
            Self.handedOff(Self.job(.waiting), after: .new),
            Self.handedOff(Self.job(.new, offered: false), after: .new),
            Self.takenOver(Self.job(.waiting)),
        ]
        for shape in shapes {
            let job = try #require(shape)
            #expect(job.offer == nil)
            #expect(ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: .none, now: t0 + 60,
                                         trigger: .automatic) == .offer(reuseKey: nil))
            // The first offer of such a job is not a re-offer.
            #expect(ReofferPolicy.autoAttempts(afterActingOn: .offer(reuseKey: nil), for: job, trigger: .automatic) == 0)
        }
    }

    /// Anything pulled: never again by itself; a tap sends it under a new key.
    @Test func reachedWaitsForATapThenUsesANewKey() throws {
        let shapes = [
            Self.handedOff(Self.job(.transferring, reached: true), after: .reached(allWritten: false, stopped: false)),
            Self.handedOff(Self.job(.transferring, reached: true), after: .reached(allWritten: true, stopped: false)),
            Self.handedOff(Self.job(.transferring, reached: true), after: .reached(allWritten: true, stopped: true)),
            Self.takenOver(Self.job(.transferring, reached: true)),
            Self.takenOver(Self.job(.transferring)),
        ]
        for shape in shapes {
            let job = try #require(shape)
            #expect(ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: .none, now: t0 + 60,
                                         trigger: .automatic) == .waitForTap)
            #expect(ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: .none, now: t0 + 60,
                                         trigger: .userTap) == .offer(reuseKey: nil))
        }
    }
}
