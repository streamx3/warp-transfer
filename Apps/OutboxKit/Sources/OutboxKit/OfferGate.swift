// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization

/// Decides, under one lock, between the receiver's StartTransfer and the app withdrawing its own
/// offer when it leaves the network (18.10, decision 10). The first one wins.
///
/// One gate per offer the app makes of a queued share. The pull starts only through `startPull`,
/// which the app hands to the core as `mayStart`; once `withdraw` has won, no pull of that offer
/// can start, whatever key the receiver names, so the app can clear the key and offer the share
/// again under a new one. Once a pull has started, `withdraw` leaves it: pulling never goes back,
/// and the share then waits for a tap, as any other that may have arrived.
///
/// `mayStart` runs synchronously on the session's actor, so this only takes a lock: no I/O, and
/// nothing that waits for the session. The app records the outcome in job.json itself.
public final class OfferGate: Sendable {
    /// What `withdraw` found.
    public enum Withdrawal: Sendable, Equatable {
        /// No pull started, and none can start any more.
        case withdrawn
        /// The receiver started pulling first: the offer stands.
        case pulled
    }

    private enum Stage {
        case offered, pulling, withdrawn
    }

    private let stage = Mutex(Stage.offered)

    public init() {}

    /// The core's `mayStart`, asked when the receiver calls StartTransfer (and again after a
    /// `retry`). True unless the offer was withdrawn; a pull already started stays allowed.
    public func startPull() -> Bool {
        stage.withLock { stage in
            switch stage {
            case .offered, .pulling:
                stage = .pulling
                return true
            case .withdrawn:
                return false
            }
        }
    }

    /// Stops any pull from starting, unless one has already started. Returns which came first.
    @discardableResult
    public func withdraw() -> Withdrawal {
        stage.withLock { stage in
            switch stage {
            case .offered, .withdrawn:
                stage = .withdrawn
                return .withdrawn
            case .pulling:
                return .pulled
            }
        }
    }

    /// Withdrawn before any pull: the offer's key must never be offered again.
    public var isWithdrawn: Bool {
        stage.withLock { $0 == .withdrawn }
    }

    /// The receiver started pulling this offer.
    public var wasPulled: Bool {
        stage.withLock { $0 == .pulling }
    }
}

/// The gate of each queued share's latest offer that may have reached its device, for the app's
/// coordinator (on the main actor), and whether an offer may go out at all (decision 10).
///
/// - `leave`, as the app leaves the network and queues a suspend of its session, shuts every
///   gate. From then until that suspend has run (`left`), no gate opens: the session is still on
///   the network, even once the app is back in front, and an offer made then would be cut off by
///   the suspend without being withdrawn, and come back after the resume under its old key. A
///   count, not a flag: a suspend queued behind an earlier one keeps them closed after the first
///   one has run.
/// - `refused`: the core refused an offer before anything went out. Its gate gives way to the one
///   before, so that a suspend finds nothing of it to withdraw, and does not count a job still
///   new as offered.
public struct OfferGates: Sendable {
    /// An offer's gate, from `open` until the core has taken or refused the offer.
    public struct Opened: Sendable {
        public let job: UUID
        public let gate: OfferGate
        /// The job's gate before this one, which `refused` puts back.
        fileprivate let replaced: OfferGate?
    }

    private var latest: [UUID: OfferGate] = [:]
    /// Suspends announced by `leave` that have not run yet.
    public private(set) var suspendsQueued = 0

    public init() {}

    /// From `leave` until every suspend queued since has run.
    public var isLeaving: Bool { suspendsQueued > 0 }

    public subscript(job: UUID) -> OfferGate? { latest[job] }

    /// The gate for a new offer of `job`, in place of the one before; nil while the app is leaving
    /// the network.
    public mutating func open(_ job: UUID) -> Opened? {
        guard !isLeaving else { return nil }
        let opened = Opened(job: job, gate: OfferGate(), replaced: latest[job])
        latest[job] = opened.gate
        return opened
    }

    /// The core refused the offer before anything went out: as if it had never been opened. A gate
    /// opened since stays. If `leave` came in between, the gate put back is shut as well.
    public mutating func refused(_ opened: Opened) {
        guard latest[opened.job] === opened.gate else { return }
        if opened.gate.isWithdrawn { opened.replaced?.withdraw() }
        latest[opened.job] = opened.replaced
    }

    /// The job is gone, or points at another device: its gate says nothing any more.
    public mutating func forget(_ job: UUID) {
        latest[job] = nil
    }

    /// The app is leaving the network and has queued a suspend of its session: shuts every gate
    /// and returns what each one found. No gate opens until that suspend has run (`left`).
    public mutating func leave() -> [UUID: OfferGate.Withdrawal] {
        suspendsQueued += 1
        return latest.mapValues { $0.withdraw() }
    }

    /// A suspend announced by `leave` has run: the session is off the network.
    public mutating func left() {
        suspendsQueued = max(0, suspendsQueued - 1)
    }
}
