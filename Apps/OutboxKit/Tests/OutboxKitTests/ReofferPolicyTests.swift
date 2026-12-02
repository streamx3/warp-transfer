// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct ReofferPolicyTests {
    static let boot = "BOOT-A"

    enum StoredOffer: Sendable { case none, sameBoot, otherBoot }

    struct Case: Sendable, CustomTestStringConvertible {
        var state: OutboxJob.State
        var text = false
        var reached = false
        var offer = StoredOffer.none
        var held = HeldTransfer.none
        var attempts = 0
        var age: TimeInterval = 60
        var currentBoot: String? = ReofferPolicyTests.boot
        var trigger = ReofferTrigger.automatic
        var expected: ReofferDecision

        var testDescription: String {
            "\(text ? "text " : "")\(state)\(reached ? "+reached" : "") offer:\(offer) held:\(held) "
                + "attempts:\(attempts) age:\(Int(age))s boot:\(currentBoot ?? "nil") \(trigger) -> \(expected)"
        }
    }

    static let key: UInt64 = 1_234_567_890
    static let day: TimeInterval = 24 * 60 * 60

    static let matrix: [Case] = [
        // Finished and declined: never again, whoever asks.
        Case(state: .finished, expected: .never),
        Case(state: .finished, held: .ended, trigger: .userTap, expected: .never),
        Case(state: .finished, held: .active, expected: .never),
        Case(state: .declined, expected: .never),
        Case(state: .declined, offer: .sameBoot, trigger: .userTap, expected: .never),

        // Stopped, transferring, or anything that reached the transfer: a tap, then a new key.
        Case(state: .stopped, expected: .waitForTap),
        Case(state: .stopped, trigger: .userTap, expected: .offer(reuseKey: nil)),
        Case(state: .stopped, offer: .sameBoot, held: .ended, trigger: .userTap, expected: .offer(reuseKey: nil)),
        Case(state: .transferring, reached: true, expected: .waitForTap),
        Case(state: .transferring, reached: true, offer: .sameBoot, trigger: .userTap, expected: .offer(reuseKey: nil)),
        Case(state: .transferring, offer: .sameBoot, held: .ended, expected: .waitForTap),
        Case(state: .failed, reached: true, offer: .sameBoot, held: .ended, expected: .waitForTap),
        Case(state: .failed, reached: true, offer: .sameBoot, held: .ended, trigger: .userTap,
             expected: .offer(reuseKey: nil)),
        Case(state: .waiting, reached: true, offer: .sameBoot, expected: .waitForTap),
        Case(state: .new, reached: true, trigger: .userTap, expected: .offer(reuseKey: nil)),

        // A transfer still offered or running is left alone, whoever asks and whatever was stored.
        Case(state: .waiting, offer: .sameBoot, held: .active, expected: .inProgress),
        Case(state: .waiting, offer: .sameBoot, held: .active, trigger: .userTap, expected: .inProgress),
        Case(state: .new, held: .active, expected: .inProgress),
        Case(state: .failed, offer: .sameBoot, held: .active, expected: .inProgress),
        Case(state: .transferring, reached: true, offer: .sameBoot, held: .active, expected: .inProgress),
        Case(state: .transferring, reached: true, offer: .sameBoot, held: .active, trigger: .userTap,
             expected: .inProgress),
        Case(state: .stopped, offer: .sameBoot, held: .active, trigger: .userTap, expected: .inProgress),
        Case(state: .waiting, offer: .sameBoot, held: .active, attempts: 3, age: 2 * day, expected: .inProgress),

        // Never reached the transfer: an ended record is retried, same boot reuses the key.
        Case(state: .waiting, offer: .sameBoot, held: .ended, expected: .retryExisting),
        Case(state: .waiting, offer: .sameBoot, held: .ended, trigger: .userTap, expected: .retryExisting),
        Case(state: .waiting, offer: .sameBoot, expected: .offer(reuseKey: key)),
        Case(state: .waiting, offer: .sameBoot, trigger: .userTap, expected: .offer(reuseKey: key)),
        Case(state: .waiting, offer: .otherBoot, expected: .offer(reuseKey: nil)),
        Case(state: .waiting, offer: .sameBoot, currentBoot: nil, expected: .offer(reuseKey: nil)),
        Case(state: .waiting, offer: .none, expected: .offer(reuseKey: nil)),
        Case(state: .failed, offer: .sameBoot, expected: .offer(reuseKey: key)),
        Case(state: .failed, offer: .otherBoot, held: .ended, expected: .retryExisting),
        // Withdrawn when the app left the network (decision 10): no key, so the ended record is
        // replaced under a new one, never retried under its own.
        Case(state: .waiting, offer: .none, held: .ended, expected: .offer(reuseKey: nil)),
        Case(state: .failed, offer: .none, held: .ended, expected: .offer(reuseKey: nil)),
        Case(state: .waiting, offer: .none, held: .ended, trigger: .userTap, expected: .offer(reuseKey: nil)),
        Case(state: .failed, offer: .none, held: .ended, trigger: .userTap, expected: .offer(reuseKey: nil)),
        Case(state: .new, expected: .offer(reuseKey: nil)),
        Case(state: .new, trigger: .userTap, expected: .offer(reuseKey: nil)),

        // A text that failed may have arrived (one call, no key): only a tap sends it again.
        Case(state: .new, text: true, expected: .offer(reuseKey: nil)),
        Case(state: .failed, text: true, expected: .waitForTap),
        Case(state: .failed, text: true, trigger: .userTap, expected: .offer(reuseKey: nil)),
        Case(state: .new, text: true, reached: true, expected: .waitForTap),
        Case(state: .finished, text: true, trigger: .userTap, expected: .never),

        // At most three automatic re-offers.
        Case(state: .waiting, offer: .sameBoot, attempts: 2, expected: .offer(reuseKey: key)),
        Case(state: .waiting, offer: .sameBoot, attempts: 3, expected: .waitForTap),
        Case(state: .waiting, offer: .sameBoot, held: .ended, attempts: 3, expected: .waitForTap),
        Case(state: .waiting, offer: .none, held: .ended, attempts: 3, expected: .waitForTap),
        Case(state: .new, attempts: 7, expected: .waitForTap),
        Case(state: .waiting, offer: .sameBoot, attempts: 3, trigger: .userTap, expected: .offer(reuseKey: key)),
        Case(state: .new, attempts: 7, trigger: .userTap, expected: .offer(reuseKey: nil)),

        // Automatic only within 24 hours of the share.
        Case(state: .waiting, offer: .otherBoot, age: day - 1, expected: .offer(reuseKey: nil)),
        Case(state: .waiting, offer: .otherBoot, age: day, expected: .waitForTap),
        Case(state: .new, age: 30 * day, expected: .waitForTap),
        Case(state: .waiting, offer: .sameBoot, held: .ended, age: day + 1, expected: .waitForTap),
        Case(state: .waiting, offer: .sameBoot, held: .ended, age: day + 1, trigger: .userTap, expected: .retryExisting),
        Case(state: .failed, offer: .sameBoot, attempts: 9, age: 30 * day, trigger: .userTap,
             expected: .offer(reuseKey: key)),
        // A clock set back makes the job look new, not old.
        Case(state: .new, age: -3600, expected: .offer(reuseKey: nil)),
    ]

    static func job(_ c: Case, now: Date) -> OutboxJob {
        var job = OutboxJob(createdAt: now - c.age,
                            payload: c.text ? .text("https://example.com/") : .files([.init(name: "a.jpg", bytes: 1)]),
                            compress: false, lastKnownState: c.state, autoAttempts: c.attempts,
                            reachedTransfer: c.reached)
        switch c.offer {
        case .none: job.offer = nil
        case .sameBoot: job.offer = .init(key: Self.key, boot: Self.boot)
        case .otherBoot: job.offer = .init(key: Self.key, boot: "BOOT-B")
        }
        return job
    }

    @Test(arguments: matrix)
    func decision(_ c: Case) {
        let now = t0
        let decision = ReofferPolicy.decide(job: Self.job(c, now: now), currentBoot: c.currentBoot,
                                            heldTransfer: c.held, now: now, trigger: c.trigger)
        #expect(decision == c.expected)
    }

    @Test func everyStateIsCovered() {
        let covered = Set(Self.matrix.map(\.state.rawValue))
        #expect(covered == Set(OutboxJob.State.allCases.map(\.rawValue)))
    }

    /// 18.10: "At most 3 automatic re-offers per job". The first offer is not a re-offer.
    @Test func aJobGoesOutOncePlusThreeReoffersWithoutATap() {
        var job = OutboxJob(createdAt: t0, payload: .files([.init(name: "a.jpg", bytes: 1)]), compress: false)
        var sent = 0
        for _ in 0..<10 {
            let decision = ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: .none, now: t0 + 60,
                                                trigger: .automatic)
            guard case .offer = decision else {
                #expect(decision == .waitForTap)
                break
            }
            sent += 1
            job.autoAttempts = ReofferPolicy.autoAttempts(afterActingOn: decision, for: job, trigger: .automatic)
            // The user left before Accept, and the suspend stopped the offer.
            job.lastKnownState = .failed
            job.offer = .init(key: Self.key, boot: Self.boot)
        }
        #expect(sent == 1 + ReofferPolicy.maxAutomaticAttempts)
        #expect(job.autoAttempts == ReofferPolicy.maxAutomaticAttempts)
        // A tap still sends, and does not count.
        let tap = ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: .none, now: t0 + 60,
                                       trigger: .userTap)
        #expect(tap == .offer(reuseKey: Self.key))
        #expect(ReofferPolicy.autoAttempts(afterActingOn: tap, for: job, trigger: .userTap) == job.autoAttempts)
    }

    // MARK: Withdrawn on leaving the network (decision 10)

    static func decideBoth(_ job: OutboxJob, held: HeldTransfer = .none) -> (automatic: ReofferDecision, tap: ReofferDecision) {
        (ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: held, now: t0 + 60, trigger: .automatic),
         ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: held, now: t0 + 60, trigger: .userTap))
    }

    static func offered(_ state: OutboxJob.State, attempts: Int = 1, reached: Bool = false,
                        text: Bool = false) -> OutboxJob {
        OutboxJob(createdAt: t0, payload: text ? .text("x") : .files([.init(name: "a.jpg", bytes: 1)]), compress: false,
                  offer: .init(key: Self.key, boot: Self.boot), lastKnownState: state, autoAttempts: attempts,
                  lastError: "Stopped", reachedTransfer: reached)
    }

    /// An offer waiting for Accept when the app left: its key goes, nothing else changes, and the
    /// next offer, retry or not, goes under a new key and counts as a re-offer.
    @Test func aWithdrawnOfferLosesItsKey() {
        let job = Self.offered(.waiting)
        let settled = ReofferPolicy.afterWithdrawal(of: job, pullStarted: false)
        #expect(settled.offer == nil)
        var expected = job
        expected.offer = nil
        #expect(settled == expected)
        for held in [HeldTransfer.none, .ended] {
            let (automatic, tap) = Self.decideBoth(settled, held: held)
            #expect(automatic == .offer(reuseKey: nil), "held: \(held)")
            #expect(tap == .offer(reuseKey: nil), "held: \(held)")
        }
        #expect(ReofferPolicy.autoAttempts(afterActingOn: .offer(reuseKey: nil), for: settled, trigger: .automatic)
                == job.autoAttempts + 1)
        // Failed (the suspend stopped it) is the same.
        #expect(ReofferPolicy.afterWithdrawal(of: Self.offered(.failed), pullStarted: false).offer == nil)
    }

    /// A first offer withdrawn while still on its way, before job.json said waiting: it counts as
    /// offered, so the re-offers that follow stay within the limit.
    @Test func aWithdrawnFirstOfferCounts() {
        let job = Self.offered(.new, attempts: 0)
        let settled = ReofferPolicy.afterWithdrawal(of: job, pullStarted: false)
        #expect(settled.lastKnownState == .waiting)
        #expect(settled.offer == nil)
        #expect(settled.autoAttempts == 0)
        #expect(ReofferPolicy.autoAttempts(afterActingOn: .offer(reuseKey: nil), for: settled, trigger: .automatic) == 1)
    }

    /// An offer withdrawn while its call was still out, as `sendFiles` records it before telling
    /// the device. The receiver declined it before the withdrawal reached it, which only its
    /// record says: the decline stands, and nothing offers the share again, by itself or on a tap.
    /// Not declined, it goes back to the queue as recorded, and out again under a new key.
    @Test(arguments: [OutboxJob.State.new, .waiting, .failed])
    func aDeclineThatCrossedTheWithdrawalStands(_ before: OutboxJob.State) {
        var withdrawn = ReofferPolicy.afterWithdrawal(of: Self.offered(before, attempts: before == .new ? 0 : 1),
                                                      pullStarted: false)
        withdrawn.lastKnownState = .failed
        withdrawn.lastError = "Withdrawn"

        let settled = ReofferPolicy.settlement(ofWithdrawnCall: withdrawn, receiverDeclined: true)
        guard case .declined(let declined) = settled else {
            Issue.record("requeued: \(settled)")
            return
        }
        var expected = withdrawn
        expected.lastKnownState = .declined
        expected.lastError = nil
        #expect(declined == expected)
        for held in [HeldTransfer.none, .ended] {
            let (automatic, tap) = Self.decideBoth(declined, held: held)
            #expect(automatic == .never, "held: \(held)")
            #expect(tap == .never, "held: \(held)")
        }

        #expect(ReofferPolicy.settlement(ofWithdrawnCall: withdrawn, receiverDeclined: false) == .requeue)
        for held in [HeldTransfer.none, .ended] {
            #expect(Self.decideBoth(withdrawn, held: held).automatic == .offer(reuseKey: nil), "held: \(held)")
        }
    }

    /// The receiver started pulling before the withdrawal: the job may arrive, so it waits for a
    /// tap, and a tap sends it under a new key.
    @Test(arguments: [OutboxJob.State.waiting, .new, .failed, .transferring])
    func aPullThatStartedFirstWaitsForATap(_ state: OutboxJob.State) {
        let job = Self.offered(state)
        let settled = ReofferPolicy.afterWithdrawal(of: job, pullStarted: true)
        #expect(settled.reachedTransfer)
        #expect(settled.offer == job.offer)
        #expect(settled.lastKnownState == job.lastKnownState)
        for held in [HeldTransfer.none, .ended] {
            let (automatic, tap) = Self.decideBoth(settled, held: held)
            #expect(automatic == .waitForTap, "held: \(held)")
            #expect(tap == .offer(reuseKey: nil), "held: \(held)")
        }
    }

    /// Finished and declined jobs are left as they are, pulled or not.
    @Test(arguments: [OutboxJob.State.finished, .declined], [false, true])
    func anEndedJobIsUnchanged(_ state: OutboxJob.State, pulled: Bool) {
        let job = Self.offered(state)
        #expect(ReofferPolicy.afterWithdrawal(of: job, pullStarted: pulled) == job)
    }

    /// A job that may have arrived already keeps everything, its key included: it waits for a tap,
    /// which uses a new key, and the withdrawal must not turn that wait into an automatic offer.
    @Test func aJobThatMayHaveArrivedIsUnchanged() {
        let jobs = [Self.offered(.stopped), Self.offered(.transferring), Self.offered(.failed, reached: true),
                    Self.offered(.waiting, reached: true), Self.offered(.failed, text: true)]
        for job in jobs {
            let settled = ReofferPolicy.afterWithdrawal(of: job, pullStarted: false)
            #expect(settled == job, "\(job.lastKnownState) reached: \(job.reachedTransfer)")
            #expect(Self.decideBoth(settled).automatic == .waitForTap)
        }
    }

    /// 18.10 with decision 10: the user leaves before Accept every time. The job still goes out
    /// once plus three times by itself, and never under a key it was offered under before.
    @Test func aWithdrawnJobGoesOutOncePlusThreeReoffersUnderNewKeys() {
        var job = OutboxJob(createdAt: t0, payload: .files([.init(name: "a.jpg", bytes: 1)]), compress: false)
        var sent = 0
        var used: Set<UInt64> = []
        for round in 0..<10 {
            // A record kept in this process (same process) or not (a new one, same boot).
            let held: HeldTransfer = round.isMultiple(of: 2) ? .none : .ended
            let decision = ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: held, now: t0 + 60,
                                                trigger: .automatic)
            guard case .offer(let reuse) = decision else {
                #expect(decision == .waitForTap)
                break
            }
            #expect(reuse == nil, "round \(round)")
            sent += 1
            job.autoAttempts = ReofferPolicy.autoAttempts(afterActingOn: decision, for: job, trigger: .automatic)
            // Offered under a new key, as `sendFiles` records it.
            let key = Self.key + UInt64(round)
            #expect(used.insert(key).inserted)
            job.offer = .init(key: key, boot: Self.boot)
            job.lastKnownState = .waiting
            // The user left before Accept: withdrawn, and the suspend ended the record.
            job = ReofferPolicy.afterWithdrawal(of: job, pullStarted: false)
            job.lastKnownState = .failed
        }
        #expect(sent == 1 + ReofferPolicy.maxAutomaticAttempts)
        #expect(job.autoAttempts == ReofferPolicy.maxAutomaticAttempts)
        // A tap still sends, under a new key, and does not count.
        for held in [HeldTransfer.none, .ended] {
            let tap = ReofferPolicy.decide(job: job, currentBoot: Self.boot, heldTransfer: held, now: t0 + 60,
                                           trigger: .userTap)
            #expect(tap == .offer(reuseKey: nil))
            #expect(ReofferPolicy.autoAttempts(afterActingOn: tap, for: job, trigger: .userTap) == job.autoAttempts)
        }
    }

    @Test func onlyAutomaticReoffersCount() {
        let new = OutboxJob(createdAt: t0, payload: .text("x"), compress: false)
        var failed = new
        failed.lastKnownState = .failed
        failed.autoAttempts = 1
        #expect(ReofferPolicy.autoAttempts(afterActingOn: .offer(reuseKey: nil), for: new, trigger: .automatic) == 0)
        #expect(ReofferPolicy.autoAttempts(afterActingOn: .offer(reuseKey: 7), for: failed, trigger: .automatic) == 2)
        #expect(ReofferPolicy.autoAttempts(afterActingOn: .retryExisting, for: failed, trigger: .automatic) == 2)
        for idle in [ReofferDecision.inProgress, .waitForTap, .never] {
            #expect(ReofferPolicy.autoAttempts(afterActingOn: idle, for: failed, trigger: .automatic) == 1)
        }
        #expect(ReofferPolicy.autoAttempts(afterActingOn: .offer(reuseKey: nil), for: failed, trigger: .userTap) == 1)
    }
}
