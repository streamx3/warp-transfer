// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

/// "May have arrived" comes only from a call that started; nothing starts after an expiry.
@Suite struct SendGateTests {
    @Test func expiryBeforeTheDialStopsIt() {
        let gate = SendGate()
        #expect(gate.expire() == .queue(reason: "out of time before dialling", mayHaveArrived: false))
        #expect(!gate.startDialing())
        #expect(!gate.startCall())
    }

    /// A dial that never connected (an address that never answers) sent nothing, and its call
    /// can no longer start.
    @Test func expiryWhileConnectingSentNothing() {
        let gate = SendGate()
        #expect(gate.startDialing())
        #expect(gate.expire() == .queue(reason: "out of time while connecting", mayHaveArrived: false))
        #expect(!gate.startCall())
    }

    @Test func expiryAfterTheCallStartedMayHaveArrived() {
        let gate = SendGate()
        #expect(gate.startDialing())
        #expect(gate.startCall())
        #expect(gate.expire() == .queue(reason: "out of time while sending", mayHaveArrived: true))
    }

    @Test func aCallNeedsADial() {
        let gate = SendGate()
        #expect(!gate.startCall())
        #expect(gate.expire() == .queue(reason: "out of time before dialling", mayHaveArrived: false))
    }

    /// The first outcome stands: a later expiry returns it, and a later settle is ignored.
    @Test func theFirstOutcomeStands() async {
        let gate = SendGate()
        #expect(gate.startDialing())
        #expect(gate.startCall())
        gate.settle(.sent)
        #expect(gate.expire() == .sent)
        gate.settle(.queue(reason: "late", mayHaveArrived: false))
        #expect(await gate.outcome() == .sent)
    }

    @Test func settlingStopsADialThatHasNotStarted() {
        let gate = SendGate()
        gate.settle(.queue(reason: "no group code", mayHaveArrived: false))
        #expect(!gate.startDialing())
        #expect(gate.expire() == .queue(reason: "no group code", mayHaveArrived: false))
    }

    @Test func aWaiterGetsTheOutcome() async {
        let gate = SendGate()
        async let outcome = gate.outcome()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(gate.startDialing())
        gate.settle(.sent)
        #expect(await outcome == .sent)
    }
}
