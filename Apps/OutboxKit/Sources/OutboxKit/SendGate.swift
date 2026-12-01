// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization

/// Decides how a send from the sheet ended. The first outcome wins. The dial, the sheet's
/// backstop and its expiring activity race for it in one lock, and the call itself starts only
/// through it (`startCall`, which the sheet hands to `DirectNote` as `mayStartCall`). So an
/// expiry before the call means nothing went out, and no dial or call starts after one.
public final class SendGate: Sendable {
    public enum Outcome: Sendable, Equatable {
        case sent
        /// Not confirmed. `mayHaveArrived`: the call went out and its answer is missing.
        case queue(reason: String, mayHaveArrived: Bool)
    }

    private enum Stage { case preparing, dialing, calling }

    private struct State {
        var stage = Stage.preparing
        /// Set once: the share is settled.
        var outcome: Outcome?
        var waiter: CheckedContinuation<Outcome, Never>?
    }

    private let state = Mutex(State())

    public init() {}

    /// False once the share is settled.
    public func startDialing() -> Bool {
        state.withLock { state in
            guard state.outcome == nil, state.stage == .preparing else { return false }
            state.stage = .dialing
            return true
        }
    }

    /// Asked just before the call. False once the share is settled.
    public func startCall() -> Bool {
        state.withLock { state in
            guard state.outcome == nil, state.stage == .dialing else { return false }
            state.stage = .calling
            return true
        }
    }

    /// Out of time. Settles the share, unless it already is, and returns the outcome that
    /// stands: "may have arrived" only if the call had started.
    @discardableResult
    public func expire() -> Outcome {
        resolve { stage in
            switch stage {
            case .preparing: .queue(reason: "out of time before dialling", mayHaveArrived: false)
            case .dialing: .queue(reason: "out of time while connecting", mayHaveArrived: false)
            case .calling: .queue(reason: "out of time while sending", mayHaveArrived: true)
            }
        }
    }

    /// The send's own outcome. Ignored once the share is settled.
    public func settle(_ outcome: Outcome) {
        resolve { _ in outcome }
    }

    /// Waits until the share is settled.
    public func outcome() async -> Outcome {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Outcome? in
                if let outcome = state.outcome { return outcome }
                state.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// Decides and settles under the lock, so no dial or call can start between the two.
    @discardableResult
    private func resolve(_ decide: (Stage) -> Outcome) -> Outcome {
        let (outcome, waiter) = state.withLock { state -> (Outcome, CheckedContinuation<Outcome, Never>?) in
            if let settled = state.outcome { return (settled, nil) }
            let outcome = decide(state.stage)
            state.outcome = outcome
            defer { state.waiter = nil }
            return (outcome, state.waiter)
        }
        waiter?.resume(returning: outcome)
        return outcome
    }
}
