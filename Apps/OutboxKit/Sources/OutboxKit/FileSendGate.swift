// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization

/// Decides, under one lock, between the receiver's StartTransfer and every reason the sheet has
/// to stop sending files itself (18.10 step 2). The first outcome stands.
///
/// The pull starts only through `startPull`, which the sheet hands to the core as `mayStart`.
/// It records `reachedTransfer` in job.json before it says yes, so a job that may have been
/// pulled is never offered again without a tap, and once the gate is settled or withdrawn no pull
/// can start. Pulling never goes back: an outcome that would forget a pull is turned into
/// `reached`, stopped if the user has stopped the pull (`markUserStopped`).
///
/// Writes into sheet/<job> happen here, under the lock, only until the gate settles; the sheet's
/// settlement writes come after. So the last write before the hand-off is always the
/// settlement's.
public final class FileSendGate: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// Delivered, confirmed by the receiver's TCP (`deliveryConfirmed`).
        case sent
        /// The receiver declined the offer.
        case declined
        /// Cancelled in the sheet before any pull: the share is dropped.
        case discarded
        /// Nothing was pulled: the app sends it by itself, under a new key.
        case new
        /// The receiver started pulling and the end was not confirmed. `allWritten`: every piece
        /// went out. `stopped`: the user stopped it.
        case reached(allWritten: Bool, stopped: Bool)
    }

    public enum Stage: Sendable, Equatable {
        case preparing
        case connecting
        case offered(key: UInt64)
        case pulling(key: UInt64)
        case settled(Outcome)
    }

    private struct State {
        var stage = Stage.preparing
        /// The job as last written into sheet/ by the gate.
        var job: OutboxJob?
        var allWritten = false
        /// The user stopped the pull (`markUserStopped`).
        var userStopped = false
        /// The monotonic time of the last tick (or of the start of connecting).
        var lastTick: ContinuousClock.Instant
        var waiters: [CheckedContinuation<Outcome, Never>] = []
    }

    private let state: Mutex<State>
    private let boot: String
    private let frozenAfter: Duration
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let write: @Sendable (OutboxJob) throws -> Void

    /// - Parameters:
    ///   - outbox: where the job is held; the gate writes sheet/<job>/job.json strictly.
    ///   - boot: stored with the offer's key.
    ///   - frozenAfter: a gap between ticks longer than this means the sheet was frozen.
    public convenience init(outbox: Outbox, boot: String? = currentBootID(),
                            frozenAfter: Duration = DirectFileLimits.leaseLive) {
        self.init(boot: boot, frozenAfter: frozenAfter, clock: { ContinuousClock.now },
                  write: { try outbox.writeJob($0, in: .sheet) })
    }

    /// Tests pass their own clock and writer.
    init(boot: String?, frozenAfter: Duration, clock: @escaping @Sendable () -> ContinuousClock.Instant,
         write: @escaping @Sendable (OutboxJob) throws -> Void) {
        self.boot = boot ?? ""
        self.frozenAfter = frozenAfter
        self.clock = clock
        self.write = write
        state = Mutex(State(lastTick: clock()))
    }

    public var stage: Stage {
        state.withLock { $0.stage }
    }

    /// The job as the gate last wrote it (waiting, then transferring), or nil before the offer.
    /// The settlement starts from it.
    public var job: OutboxJob? {
        state.withLock { $0.job }
    }

    /// The session is starting. False once the share is settled.
    public func startConnecting() -> Bool {
        state.withLock { state in
            guard state.stage == .preparing else { return false }
            state.stage = .connecting
            state.lastTick = clock()
            return true
        }
    }

    /// About to offer `job`, held in sheet/, under `key`. Writes job.json as waiting with the
    /// offer, under the lock. False (send nothing) if the share is settled, or if the write
    /// fails, which settles it as `new`: an offer must never go out unrecorded.
    public func offering(_ key: UInt64, job: OutboxJob) -> Bool {
        var settledNow: (Outcome, [CheckedContinuation<Outcome, Never>])?
        let offered = state.withLock { state -> Bool in
            guard state.stage == .connecting else { return false }
            var waiting = job
            waiting.lastKnownState = .waiting
            waiting.offer = OutboxJob.Offer(key: key, boot: boot)
            waiting.lastError = nil
            do {
                try write(waiting)
            } catch {
                settledNow = Self.resolve(&state, .new)
                return false
            }
            state.job = waiting
            state.stage = .offered(key: key)
            return true
        }
        if let (outcome, waiters) = settledNow { waiters.forEach { $0.resume(returning: outcome) } }
        return offered
    }

    /// The core's `mayStart`, asked once when the receiver calls StartTransfer. True only if the
    /// offer is out and nothing has settled, the last tick is at most `frozenAfter` old, and
    /// job.json now says transferring with `reachedTransfer`, written and fsynced. Then the gate
    /// is pulling.
    ///
    /// A tick gap means the sheet was frozen: the gate expires, as on `expire()`. A failed write
    /// (the folder has moved: the app took the job over) settles it as `new`. Either way the
    /// receiver is turned down with no byte sent.
    public func startPull() -> Bool {
        var settledNow: (Outcome, [CheckedContinuation<Outcome, Never>])?
        let started = state.withLock { state -> Bool in
            guard case .offered(let key) = state.stage, var pulled = state.job else { return false }
            if clock() - state.lastTick > frozenAfter {
                settledNow = Self.resolve(&state, Self.expiry(of: state))
                return false
            }
            pulled.lastKnownState = .transferring
            pulled.reachedTransfer = true
            do {
                try write(pulled)
            } catch {
                settledNow = Self.resolve(&state, .new)
                return false
            }
            state.job = pulled
            state.stage = .pulling(key: key)
            return true
        }
        if let (outcome, waiters) = settledNow { waiters.forEach { $0.resume(returning: outcome) } }
        return started
    }

    /// Every piece has been written (the core's `allWritten`). Decides "Not confirmed; it may
    /// have arrived." over "Not sent completely." if the pull ends unconfirmed.
    public func markAllWritten() {
        state.withLock { $0.allWritten = true }
    }

    /// The user stopped the pull (Stop, or Cancel once pulling). From now on whatever cuts the
    /// pull keeps it as stopped: `new` or `declined` (a stop, a failure, the receiver's own stop
    /// or cancel), an expiry, or a tick that finds the sheet was frozen. An ending the pull
    /// reached first stands as given: `sent`, or a `reached` the sender passes for a pull that
    /// finished unconfirmed. True if recorded; false before the pull (withdraw the offer instead)
    /// and once settled (the first outcome stands), when there is nothing to stop.
    @discardableResult
    public func markUserStopped() -> Bool {
        state.withLock { state in
            guard case .pulling = state.stage else { return false }
            state.userStopped = true
            return true
        }
    }

    /// Every `DirectFileLimits.leaseRenew` (2 s). Returns the outcome if this tick found a gap
    /// longer than `frozenAfter` since the last one (the sheet was frozen) and so expired the
    /// gate; the caller then settles as on an expiry. Nil otherwise. Renew the lease only after
    /// a nil.
    @discardableResult
    public func tick() -> Outcome? {
        var settledNow: (Outcome, [CheckedContinuation<Outcome, Never>])?
        state.withLock { state in
            if case .settled = state.stage { return }
            let now = clock()
            if now - state.lastTick > frozenAfter {
                settledNow = Self.resolve(&state, Self.expiry(of: state))
            } else {
                state.lastTick = now
            }
        }
        guard let (outcome, waiters) = settledNow else { return nil }
        waiters.forEach { $0.resume(returning: outcome) }
        return outcome
    }

    /// Why the sheet withdraws its offer. There is no default: Cancel drops the share, a hand-off
    /// keeps it for the app, and the first outcome stands, so a later `settle` cannot turn one
    /// into the other.
    public enum Withdrawal: Sendable {
        /// The user cancelled while waiting: the share is dropped (`discarded`).
        case cancel
        /// Continue, the host leaving, `net.wanted` and the like: the app sends it (`new`).
        case handOff
    }

    /// Stops the offer from being pulled. Returns nil once the receiver is pulling: stop the pull
    /// instead, and settle as it ends. Otherwise no pull can start any more and the share is
    /// settled; returns the outcome that stands, which may be an earlier one (an expiry, or a
    /// pull that has ended). Settle with that outcome, not with the one asked for.
    public func withdraw(_ reason: Withdrawal) -> Outcome? {
        var settledNow: (Outcome, [CheckedContinuation<Outcome, Never>])?
        let standing = state.withLock { state -> Outcome? in
            switch state.stage {
            case .pulling:
                return nil
            case .settled(let done):
                return done
            case .preparing, .connecting, .offered:
                let resolved = Self.resolve(&state, reason == .cancel ? .discarded : .new)
                settledNow = resolved
                return resolved.0
            }
        }
        if let (outcome, waiters) = settledNow { waiters.forEach { $0.resume(returning: outcome) } }
        return standing
    }

    /// Out of time: the activity expired, or the sheet was frozen. Settles the share for the
    /// stage reached, unless it already is, and returns the outcome that stands: `new` before
    /// the pull, `reached` once pulling (stopped if the user has stopped it). No pull starts
    /// afterwards.
    @discardableResult
    public func expire() -> Outcome {
        settle { state in Self.expiry(of: state) }
    }

    /// The send's own outcome. Ignored once the share is settled; returns the outcome that stands.
    ///
    /// Never forgets a pull, and never drops a share that was not offered: while pulling, `new`
    /// and `declined` become `reached` (stopped if the user has stopped the pull), and
    /// `discarded` (Cancel) becomes a stopped `reached`;
    /// before any pull, `sent` becomes `reached(allWritten: true)` (tap only, never lost or sent
    /// twice by itself); `declined` before an offer becomes `new`.
    @discardableResult
    public func settle(_ outcome: Outcome) -> Outcome {
        settle { _ in outcome }
    }

    /// Waits until the share is settled.
    public func outcome() async -> Outcome {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Outcome? in
                if case .settled(let outcome) = state.stage { return outcome }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    // MARK: Details

    private func settle(_ decide: (State) -> Outcome) -> Outcome {
        let (outcome, waiters) = state.withLock { state -> (Outcome, [CheckedContinuation<Outcome, Never>]) in
            if case .settled(let done) = state.stage { return (done, []) }
            return Self.resolve(&state, decide(state))
        }
        waiters.forEach { $0.resume(returning: outcome) }
        return outcome
    }

    /// Settles under the caller's lock with `outcome` made consistent with the stage. Returns it
    /// with the waiters to resume once the lock is released.
    private static func resolve(_ state: inout State, _ outcome: Outcome)
        -> (Outcome, [CheckedContinuation<Outcome, Never>]) {
        let standing: Outcome
        switch (state.stage, outcome) {
        case (.pulling, .new), (.pulling, .declined):
            standing = .reached(allWritten: state.allWritten, stopped: state.userStopped)
        case (.pulling, .discarded):
            standing = .reached(allWritten: state.allWritten, stopped: true)
        case (.preparing, .sent), (.connecting, .sent), (.offered, .sent):
            standing = .reached(allWritten: true, stopped: false)
        case (.preparing, .declined), (.connecting, .declined):
            standing = .new
        default:
            standing = outcome
        }
        state.stage = .settled(standing)
        defer { state.waiters = [] }
        return (standing, state.waiters)
    }

    private static func expiry(of state: State) -> Outcome {
        if case .pulling = state.stage { return .reached(allWritten: state.allWritten, stopped: state.userStopped) }
        return .new
    }
}
