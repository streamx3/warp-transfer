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
    /// Failed or stopped, so `retry()` can offer it again under the same key, while the job still
    /// names it.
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

/// What becomes of a share whose offer the app withdrew while the offer call was still out
/// (decision 10), once the call is back and its device has been told
/// (`ReofferPolicy.settlement(ofWithdrawnCall:receiverDeclined:)`).
public enum WithdrawnCallSettlement: Sendable, Equatable {
    /// The receiver declined the offer before the withdrawal reached it: write this job.json
    /// (declined), then remove the job, as after any decline.
    case declined(OutboxJob)
    /// Forget the record, so no Retry is left under its key, and put the job back in ready/ as
    /// recorded for the withdrawal: it goes out again under a new key, or waits for a tap.
    case requeue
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

        if mayHaveArrived(job) {
            return trigger == .userTap ? .offer(reuseKey: nil) : .waitForTap
        }

        if trigger == .automatic {
            let tooOld = now.timeIntervalSince(job.createdAt) >= automaticWindow
            if job.autoAttempts >= maxAutomaticAttempts || tooOld { return .waitForTap }
        }
        // Only under the key the job still names. A job with none was withdrawn when the app left
        // the network (decision 10, `afterWithdrawal`): its ended record is replaced under a new
        // key, so the device shows a new row with a fresh prompt. A same-key retry would turn its
        // old row back to waiting without one (src/server.py:587-596 vs :620).
        if heldTransfer == .ended, job.offer != nil { return .retryExisting }
        // Op keys are uptime microseconds: a stored key means something only in its own boot.
        if let offer = job.offer, let currentBoot, offer.boot == currentBoot {
            return .offer(reuseKey: offer.key)
        }
        return .offer(reuseKey: nil)
    }

    /// Whether the job may have reached the device under its last key, so that only a tap sends
    /// it again, under a new key.
    ///
    /// Upstream resets any row whose key matches back to waiting, whatever its status
    /// (src/server.py:587-596). Once the receiver has pulled, the row may have finished, so the
    /// old key is never used again and nothing goes out without the user. Transferring implies
    /// reachedTransfer; it is checked as well in case the flag was not yet written.
    /// A text is one unary call that upstream stores on arrival (src/server.py:721-735): after a
    /// failure the client cannot tell a lost reply from a lost request. So the coordinator
    /// records failed for a text only once the call went out (a peer that is not online leaves
    /// the job as it was), and a failed text is never re-sent by itself.
    static func mayHaveArrived(_ job: OutboxJob) -> Bool {
        let isText = if case .text = job.payload { true } else { false }
        return job.reachedTransfer || job.lastKnownState == .stopped || job.lastKnownState == .transferring
            || (isText && job.lastKnownState == .failed)
    }

    /// The job once the app has withdrawn its offer on leaving the network (decision 10).
    ///
    /// A same-key re-offer turns upstream's row back to waiting without a new desktop
    /// notification (src/server.py:587-596 vs :620, src/ops.py:270), so the laptop's user is never
    /// told. A withdrawn offer's key is dropped instead, and the next offer goes under a new key:
    /// a new row with a fresh prompt, beside one "cancelled by sender".
    ///
    /// - `pullStarted` (the receiver won the race, `OfferGate`): `reachedTransfer`, so it waits for
    ///   a tap and is never sent twice by itself. The key is kept; a tap uses a new one anyway.
    /// - Finished, declined, or one that may have arrived already: unchanged. A wait for a tap is
    ///   never weakened.
    /// - Otherwise the key is dropped. A job still new counts as offered (waiting): an offer went
    ///   out or was on its way, and the re-offers stay within `maxAutomaticAttempts`.
    public static func afterWithdrawal(of job: OutboxJob, pullStarted: Bool) -> OutboxJob {
        guard !job.lastKnownState.isFinal else { return job }
        var settled = job
        if pullStarted {
            settled.reachedTransfer = true
            return settled
        }
        guard !mayHaveArrived(job) else { return job }
        settled.offer = nil
        if settled.lastKnownState == .new { settled.lastKnownState = .waiting }
        return settled
    }

    /// How a share whose offer was withdrawn while its call was still out is settled (decision
    /// 10), once the call is back and its device has been told. `job` is as recorded for the
    /// withdrawal (`afterWithdrawal`); `receiverDeclined`: its record had ended declined.
    ///
    /// The app learns which record the call made only once the call is back, so a decline that
    /// came meanwhile is in the record alone, not in job.json. It stands: requeued, the share
    /// would go out again by itself under a new key, a new row and a fresh prompt on the device
    /// whose user refused it.
    public static func settlement(ofWithdrawnCall job: OutboxJob, receiverDeclined: Bool) -> WithdrawnCallSettlement {
        guard receiverDeclined else { return .requeue }
        var declined = job
        declined.lastKnownState = .declined
        declined.lastError = nil
        return .declined(declined)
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
