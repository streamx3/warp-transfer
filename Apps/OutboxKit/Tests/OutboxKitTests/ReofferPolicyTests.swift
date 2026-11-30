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
