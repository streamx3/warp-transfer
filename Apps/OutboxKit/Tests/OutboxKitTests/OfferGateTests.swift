// SPDX-License-Identifier: MPL-2.0

import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OutboxKit

/// The app's own offers against its withdrawal on leaving the network (decision 10): the first
/// one wins, and a pull never goes back.
@Suite struct OfferGateTests {
    /// A pull that started first stands: leaving the network does not take it back, so the job
    /// keeps its key and waits for a tap rather than going out again under a new one.
    @Test func aPullThatStartedFirstStands() {
        let gate = OfferGate()
        #expect(!gate.isWithdrawn && !gate.wasPulled)
        #expect(gate.startPull())
        #expect(gate.withdraw() == .pulled)
        #expect(!gate.isWithdrawn)
        #expect(gate.wasPulled)
        // A retry of the same record asks again: still allowed.
        #expect(gate.startPull())
        #expect(gate.withdraw() == .pulled)
    }

    /// Once withdrawn, no pull starts, however often the receiver asks, and the withdrawal holds.
    @Test func aWithdrawnOfferIsNeverPulled() {
        let gate = OfferGate()
        #expect(gate.withdraw() == .withdrawn)
        #expect(gate.isWithdrawn && !gate.wasPulled)
        #expect(!gate.startPull())
        #expect(!gate.startPull())
        #expect(gate.withdraw() == .withdrawn)
        #expect(gate.isWithdrawn && !gate.wasPulled)
    }

    /// A pull and a withdrawal at the same moment, 2,000 times: exactly one wins each time, and
    /// both sides agree on which.
    @Test func racesHaveOneWinner() {
        let rounds = 2000
        let outcomes = Mutex((pulled: 0, withdrawn: 0, disagreed: 0))
        for round in 0..<rounds {
            let gate = OfferGate()
            let pull = Mutex<Bool?>(nil)
            let withdrawal = Mutex<OfferGate.Withdrawal?>(nil)
            // Sides swap each round, so neither always runs on the thread that starts first.
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == round % 2 {
                    let started = gate.startPull()
                    pull.withLock { $0 = started }
                } else {
                    let found = gate.withdraw()
                    withdrawal.withLock { $0 = found }
                }
            }
            let started = pull.withLock { $0 } ?? false
            let found = withdrawal.withLock { $0 }
            outcomes.withLock {
                if started != (found == .pulled) || started == gate.isWithdrawn { $0.disagreed += 1 }
                if started { $0.pulled += 1 } else { $0.withdrawn += 1 }
            }
        }
        let result = outcomes.withLock { $0 }
        #expect(result.disagreed == 0)
        #expect(result.pulled + result.withdrawn == rounds)
        // Both orders happen; a gate that always let one side win would not show it.
        #expect(result.pulled > 0, "\(result)")
        #expect(result.withdrawn > 0, "\(result)")
    }
}

/// Which offers a suspend withdraws, and when none may go out (decision 10).
@Suite struct OfferGatesTests {
    let job = UUID()

    /// `open`, outside the expectation macros, which take no mutating call.
    func open(_ gates: inout OfferGates, _ job: UUID? = nil) throws -> OfferGates.Opened {
        let opened = gates.open(job ?? self.job)
        return try #require(opened)
    }

    /// An offer the core refused before anything went out leaves nothing to withdraw: otherwise
    /// the next suspend would count a job still new as offered and use up one of its automatic
    /// offers (review finding: the gate stayed registered after a preflight refusal).
    @Test func aRefusedOfferLeavesNothingToWithdraw() throws {
        var gates = OfferGates()
        let opened = try open(&gates)
        gates.refused(opened)
        #expect(gates[job] == nil)
        let found = gates.leave()
        #expect(found.isEmpty)
        #expect(!opened.gate.isWithdrawn)
    }

    /// The gate before a refused offer is back, so the offer before it, which went out, is still
    /// withdrawn by the next suspend.
    @Test func aRefusalPutsBackTheGateBefore() throws {
        var gates = OfferGates()
        let first = try open(&gates)
        let second = try open(&gates)
        #expect(gates[job] === second.gate)
        gates.refused(second)
        #expect(gates[job] === first.gate)
        let found = gates.leave()
        #expect(found == [job: .withdrawn])
        #expect(first.gate.isWithdrawn)
    }

    /// A refusal of an older offer leaves a gate opened since, and so does one of an offer whose
    /// job was forgotten meanwhile.
    @Test func aLateRefusalLeavesLaterGates() throws {
        var gates = OfferGates()
        let older = try open(&gates)
        let newer = try open(&gates)
        gates.refused(older)
        #expect(gates[job] === newer.gate)

        gates.forget(job)
        gates.refused(newer)
        #expect(gates[job] == nil)
    }

    /// A suspend during an offer that the core then refuses: the gate put back is shut too, so no
    /// pull of the offer before starts after the app has left the network.
    @Test func aRefusalDuringALeaveKeepsEveryGateShut() throws {
        var gates = OfferGates()
        let first = try open(&gates)
        let second = try open(&gates)
        let found = gates.leave()
        #expect(found == [job: .withdrawn])
        gates.refused(second)
        #expect(gates[job] === first.gate)
        #expect(first.gate.isWithdrawn)
        #expect(!first.gate.startPull())
    }

    /// From a suspend's announcement until it has run, no offer opens, even with the app in front
    /// again: the suspend would cut it off without its being withdrawn, and the resume would offer
    /// it again under its old key (review finding: the window before a queued suspend).
    @Test func noOfferOpensUntilTheQueuedSuspendHasRun() throws {
        var gates = OfferGates()
        let offered = try open(&gates)
        let found = gates.leave()
        #expect(found == [job: .withdrawn])
        #expect(offered.gate.isWithdrawn)
        #expect(gates.isLeaving)
        let other = gates.open(UUID())
        let again = gates.open(job)
        #expect(other == nil && again == nil)
        #expect(gates[job] === offered.gate)
        gates.left()
        #expect(!gates.isLeaving)
        let next = try open(&gates)
        #expect(!next.gate.isWithdrawn)
    }

    /// Two suspends queued (the app came back and left again before the first one ran): the first
    /// one running does not open the gates while the second is still queued.
    @Test func aSecondQueuedSuspendKeepsThemClosed() throws {
        var gates = OfferGates()
        _ = gates.leave()
        _ = gates.leave()
        gates.left()
        #expect(gates.isLeaving)
        let early = gates.open(job)
        #expect(early == nil)
        gates.left()
        #expect(!gates.isLeaving)
        _ = try open(&gates)
        // An extra `left` leaves no credit that would open the next suspend's window early.
        gates.left()
        _ = gates.leave()
        #expect(gates.isLeaving)
        let late = gates.open(job)
        #expect(late == nil)
    }
}
