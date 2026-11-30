// SPDX-License-Identifier: MPL-2.0

import Foundation

/// What set off an attempt to send a queued job.
public enum ReofferTrigger: Sendable {
    /// A drain: launch, foreground, the Darwin signal, or the device coming online.
    case automatic
    /// The user tapped Send now or Send again.
    case userTap
}

/// The job's transfer in this process's transfer table, if any.
public enum HeldTransfer: Sendable {
    /// None: a new process, or the record was removed.
    case none
    /// Still offered or running (calculating, waiting for Accept, transferring). `retry()`
    /// refuses an active record, and a second offer would duplicate it.
    case active
    /// Failed or stopped, so `retry()` can offer it again under the same key.
    case ended
}

public enum ReofferDecision: Sendable, Equatable {
    /// Call `retry()` on the ended transfer this process still holds (same key).
    case retryExisting
    /// Make a new offer, under `reuseKey` if set, else under a new key.
    case offer(reuseKey: UInt64?)
    /// The transfer is still under way: do nothing, and count no attempt.
    case inProgress
    /// Leave it queued until the user taps.
    case waitForTap
    /// Never send it again.
    case never
}

/// Whether and how a queued job is offered again. Pure.
///
/// `autoAttempts` counts automatic *re-offers*: the first offer of a new job is not one. The
/// caller stores `autoAttempts(afterActingOn:for:trigger:)` when it acts on a decision, so a job
/// goes out at most once plus `maxAutomaticAttempts` times without a tap (18.10).
public enum ReofferPolicy {
    /// Automatic re-offers allowed after the first offer.
    public static let maxAutomaticAttempts = 3
    /// Older jobs wait for a tap; nothing is deleted without the user.
    public static let automaticWindow: TimeInterval = 24 * 60 * 60

    /// - Parameters:
    ///   - currentBoot: `currentBootID()`; nil never matches a stored offer.
    ///   - heldTransfer: the job's transfer in this process's table, if any.
    public static func decide(job: OutboxJob, currentBoot: String?, heldTransfer: HeldTransfer, now: Date,
                              trigger: ReofferTrigger) -> ReofferDecision {
        if job.lastKnownState.isFinal { return .never }
        // Whatever the job last recorded, a live offer or pull must be left to finish.
        if heldTransfer == .active { return .inProgress }

        // Upstream resets any row whose key matches back to waiting, whatever its status
        // (src/server.py:587-596). Once the receiver has pulled, the row may have finished, so the
        // old key is never used again and nothing goes out without the user. Transferring
        // implies reachedTransfer; it is checked as well in case the flag was not yet written.
        // A text is one unary call that upstream stores on arrival (src/server.py:721-735):
        // after a failure the client cannot tell a lost reply from a lost request. So the
        // coordinator records failed for a text only once the call went out (a peer that is not
        // online leaves the job as it was), and a failed text is never re-sent by itself.
        let isText = if case .text = job.payload { true } else { false }
        let mayHaveArrived = job.reachedTransfer || job.lastKnownState == .stopped
            || job.lastKnownState == .transferring || (isText && job.lastKnownState == .failed)
        if mayHaveArrived {
            return trigger == .userTap ? .offer(reuseKey: nil) : .waitForTap
        }

        if trigger == .automatic {
            let tooOld = now.timeIntervalSince(job.createdAt) >= automaticWindow
            if job.autoAttempts >= maxAutomaticAttempts || tooOld { return .waitForTap }
        }
        if heldTransfer == .ended { return .retryExisting }
        // Op keys are uptime microseconds: a stored key means something only in its own boot.
        if let offer = job.offer, let currentBoot, offer.boot == currentBoot {
            return .offer(reuseKey: offer.key)
        }
        return .offer(reuseKey: nil)
    }

    /// The `autoAttempts` to store after acting on `decision`: one more for an automatic offer
    /// or retry of a job that has been offered before (its lastKnownState is not new), unchanged
    /// otherwise.
    public static func autoAttempts(afterActingOn decision: ReofferDecision, for job: OutboxJob,
                                    trigger: ReofferTrigger) -> Int {
        guard trigger == .automatic, job.lastKnownState != .new else { return job.autoAttempts }
        switch decision {
        case .retryExisting, .offer: return job.autoAttempts + 1
        case .inProgress, .waitForTap, .never: return job.autoAttempts
        }
    }
}
