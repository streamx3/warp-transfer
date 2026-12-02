// SPDX-License-Identifier: MPL-2.0

import Foundation

/// What the app does with a job in sheet/ (18.10 step 2, "Takeover").
public enum SheetDecision: Sendable, Equatable {
    /// A sheet may still hold it: leave it alone.
    case keep
    /// The sheet is gone: move the job to ready/ and write it as this.
    case takeOver(OutboxJob)
    /// Delivered or declined: remove it.
    case discard
}

/// How the sheet settles its job once the gate has an outcome (18.10 step 2, flow step 9).
/// `Outbox.settleSheetJob` carries it out in the order given here for a held job.
public enum SheetSettlement: Sendable, Equatable {
    /// Delivered: record it in `SentFilesJournal` first, then write this job.json (finished),
    /// then remove the job. The record comes first because it is what settles a job the app
    /// takes over meanwhile; a `movedAway` from the write must not skip it.
    case sent(OutboxJob)
    /// Declined on the receiver: write this job.json (declined), then remove the job. Marked
    /// first, so a takeover that wins the race never sends it.
    case declined(OutboxJob)
    /// Cancelled in the sheet before any pull: write this job.json, then remove the job. It is
    /// written as declined (final, so never sent again and not waiting) for the same reason.
    case discard(OutboxJob)
    /// For the app: write this job.json, then hand the job off to ready/, only if that write
    /// succeeded (a failed one leaves the job to the app's takeover). A job never held is
    /// written in staging/ and committed instead.
    case handOff(OutboxJob)
}

/// The shapes a job leaves the sheet in, for the sheet's own settlement and for the app's
/// takeover. Pure. Both hand the app only shapes `ReofferPolicy` already handles:
/// - nothing pulled: `new` with no key, which the app sends by itself under a new key (a new row
///   and a fresh prompt on the receiver; a same-key re-offer would revive a silent row);
/// - anything pulled: `reachedTransfer`, which the app sends again only on a tap, under a new key.
public enum SheetPolicy {
    /// The app's wording for a pull that may have completed.
    public static let unconfirmedError = "Not confirmed; it may have arrived."
    /// A pull cut before every piece was written.
    public static let notCompletedError = "Not sent completely."

    /// Whether the sheet that sent `job` may still be running: the lease names this job and is
    /// neither from another boot nor 30 s without a renewal. An absent lease, or one for another
    /// job (a later sheet replaced it once it went stale), does not hold it.
    public static func isHeld(_ job: UUID, lease: SheetLease?, currentBoot: String?, now: Date) -> Bool {
        guard let lease, lease.job == job else { return false }
        return !lease.isAbandoned(now: now, boot: currentBoot)
    }

    /// The app's decision on a job in sheet/.
    ///
    /// Call it on the job as read, to know whether to move it. Only once the job has been moved
    /// out of sheet/ is job.json final (every later sheet write fails), so read it again then and
    /// decide on that copy (`takenOver`): `Outbox.takeOverSheetJobs` does both.
    ///
    /// - Parameter sentRecord: `SentFilesJournal` has a record for the job: the sheet delivered it.
    public static func decide(job: OutboxJob, lease: SheetLease?, sentRecord: Bool, currentBoot: String?,
                              now: Date) -> SheetDecision {
        if isHeld(job.id, lease: lease, currentBoot: currentBoot, now: now) { return .keep }
        return takenOver(job, sentRecord: sentRecord)
    }

    /// The decision for a job the app now owns (never `keep`): finished, declined or recorded as
    /// sent → removed; pulled → failed (or as the sheet settled it) with `reachedTransfer`;
    /// anything else → `new` with no key.
    public static func takenOver(_ job: OutboxJob, sentRecord: Bool) -> SheetDecision {
        if sentRecord || job.lastKnownState.isFinal { return .discard }
        return .takeOver(mayHaveBeenPulled(job) ? reached(job) : fresh(job))
    }

    /// The sheet's settlement of `job` (as the gate last wrote it, or as held) for `outcome`.
    public static func settlement(of job: OutboxJob, after outcome: FileSendGate.Outcome) -> SheetSettlement {
        switch outcome {
        case .sent:
            var finished = job
            finished.lastKnownState = .finished
            finished.lastError = nil
            return .sent(finished)
        case .declined:
            var declined = job
            declined.lastKnownState = .declined
            return .declined(declined)
        case .discarded:
            var cancelled = job
            cancelled.lastKnownState = .declined
            return .discard(cancelled)
        case .new:
            // The gate never settles as new after a pull; a job.json that says otherwise wins.
            return .handOff(mayHaveBeenPulled(job) ? reached(job) : fresh(job))
        case .reached(let allWritten, let stopped):
            var cut = job
            cut.lastKnownState = stopped ? .stopped : .failed
            cut.reachedTransfer = true
            cut.lastError = allWritten ? unconfirmedError : notCompletedError
            return .handOff(cut)
        }
    }

    // MARK: Details

    /// As `ReofferPolicy` judges "may have arrived", from job.json alone.
    static func mayHaveBeenPulled(_ job: OutboxJob) -> Bool {
        let isText = if case .text = job.payload { true } else { false }
        return job.reachedTransfer || job.lastKnownState == .transferring || job.lastKnownState == .stopped
            || (isText && job.lastKnownState == .failed)
    }

    /// Nothing pulled: as if never offered.
    private static func fresh(_ job: OutboxJob) -> OutboxJob {
        var fresh = job
        fresh.lastKnownState = .new
        fresh.offer = nil
        fresh.lastError = nil
        return fresh
    }

    /// Pulled, ending unknown. A failure or stop the sheet already recorded keeps its own words.
    private static func reached(_ job: OutboxJob) -> OutboxJob {
        var cut = job
        cut.reachedTransfer = true
        switch job.lastKnownState {
        case .failed, .stopped:
            if cut.lastError == nil { cut.lastError = unconfirmedError }
        default:
            cut.lastKnownState = .failed
            cut.lastError = unconfirmedError
        }
        return cut
    }
}
