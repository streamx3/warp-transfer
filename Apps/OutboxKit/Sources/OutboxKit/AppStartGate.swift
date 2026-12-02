// SPDX-License-Identifier: MPL-2.0

import Foundation

/// The app's side of the port lock (18.10 step 2, "Coexistence with the app", point 4): what it
/// does before each start of its session, and after a start that failed. Pure: the app reads the
/// lease and the clock and acts on the answer.
///
/// - **Before every start** (launch, Try Again, the resume on foreground, a settings change that
///   restarts the session): a live lease means a sheet is sending files on the app's ports. The
///   app posts net.wanted (again every second while the lease stays live, `asksForNetwork`),
///   shows `finishingLine`, and waits, looking every `DirectFileLimits.appPoll` and at once on
///   net.released, for at most `appWait` (60 s). Then it starts, and the bind decides.
/// - **After a start that failed:** if a sheet renewed or released its lease in the last 2 min,
///   the ports may still be the sheet's (frozen while bound, or not yet closed). The app tries
///   again after 2, 4, 8… s while it is in front, until 60 s after the first failure, and shows
///   `lettingGoLine` meanwhile. After that, today's failed state, with Try Again.
///
/// One value per episode: from the first look at the lease until the session runs, the app
/// gives up, or it leaves the front; the app then calls `reset()`. The wait and the retries are
/// bounded across the episode, so a retry never waits another 60 s on the lease it waited on.
/// Times are wall-clock, like the lease's: a clock that jumps either way ends a wait or a series
/// early, and never makes one longer.
public struct AppStartGate: Sendable, Equatable {
    public enum BeforeStart: Sendable, Equatable {
        /// No sheet holds the ports: start now.
        case start
        /// A sheet holds a live lease: wait, showing how far it is.
        case wait(SheetLease)
        /// This episode has waited `appWait` and this lease is still live: start anyway.
        case startAnyway(SheetLease)
    }

    public enum AfterFailure: Sendable, Equatable {
        /// Start again after this long, if the app is still in front then.
        case retry(after: Duration)
        /// Leave the failed state to the user (Try Again). The episode is over.
        case giveUp
    }

    /// The line shown while the app waits on a live lease. The percentage only once the receiver
    /// pulls: a sheet still connecting or waiting for an Accept hands off at once on net.wanted.
    public static func finishingLine(_ lease: SheetLease) -> String {
        guard let percent = pullPercent(lease) else { return "Finishing a share from the share sheet…" }
        return "Finishing a share from the share sheet… \(percent)%"
    }

    /// Whole percent, rounded down, in integers: 29 of 100 bytes is 29 %, where 0.29 × 100 in
    /// floating point would show 28. 100 % only once every byte is out.
    static func pullPercent(_ lease: SheetLease) -> Int? {
        guard lease.pullProgress != nil else { return nil }
        // At most 100, since done <= total: the full-width division cannot overflow.
        let done = min(lease.bytes, lease.total)
        return Int(lease.total.dividingFullWidth(done.multipliedFullWidth(by: 100)).quotient)
    }

    /// The line shown while a failed start is retried (failure mode 20).
    public static let lettingGoLine = "Waiting for the share sheet to let go of the network…"

    /// When this episode first saw a live lease.
    public private(set) var waitingSince: Date?
    /// When this episode's first failed start came.
    public private(set) var failingSince: Date?
    /// Retries handed out since then.
    public private(set) var retries = 0
    /// When this episode last asked a sheet for the ports (net.wanted), and which one.
    public private(set) var askedAt: Date?
    private var askedOf: SheetLease?

    public init() {}

    /// Before a start of the session.
    public mutating func beforeStart(lease: SheetLease?, now: Date, currentBoot: String?) -> BeforeStart {
        guard let lease, lease.isLive(now: now, boot: currentBoot) else { return .start }
        let since = waitingSince ?? now
        waitingSince = since
        return abs(now.timeIntervalSince(since)) < DirectFileLimits.appWait.timeInterval
            ? .wait(lease) : .startAnyway(lease)
    }

    /// Whether to post net.wanted now, for a lease `beforeStart` found live (`.wait` or
    /// `.startAnyway`): at once for a sheet not yet asked in this episode, and again every
    /// `DirectFileLimits.appAskAgain` (1 s) for as long as its lease stays live.
    ///
    /// Again, because one post can go unheard: a Darwin notification reaches only the observers
    /// registered when it is posted, and posts coalesce. A sheet that registered after the one
    /// post (it acquires the lease first) would go on waiting for an Accept, with no cap while its
    /// host is active, and the app would wait its 60 s and then retry for 60 s more against ports
    /// the sheet still holds. The sheet takes a repeat as it took the first: its decision sticks.
    public mutating func asksForNetwork(lease: SheetLease, now: Date) -> Bool {
        if let askedAt, let askedOf, askedOf.isSameHolder(as: lease),
           abs(now.timeIntervalSince(askedAt)) < DirectFileLimits.appAskAgain.timeInterval {
            return false
        }
        askedAt = now
        askedOf = lease
        return true
    }

    /// A start of the session ended `.failed`.
    ///
    /// - Parameters:
    ///   - lease: sheet-session.json as it is now (a released record counts: it says when).
    ///   - inFront: the app is in front. Out of it, the next foreground's resume is the retry.
    public mutating func startFailed(lease: SheetLease?, inFront: Bool, now: Date,
                                     currentBoot: String?) -> AfterFailure {
        let since = failingSince ?? now
        let left = DirectFileLimits.appRetryWindow.timeInterval - abs(now.timeIntervalSince(since))
        guard inFront, left > 0, lease?.isRecent(now: now, boot: currentBoot) == true else {
            reset()
            return .giveUp
        }
        failingSince = since
        let doubled = DirectFileLimits.appFirstRetry * (1 << min(retries, 16))
        retries += 1
        return .retry(after: min(doubled, .seconds(left)))
    }

    /// Ends the episode: the session runs, the app gave up, it left the front, or the user tried
    /// again.
    public mutating func reset() {
        self = AppStartGate()
    }
}

/// Whether the app may replace its stored ConnectID (18.10 step 2, P4). Pure.
///
/// The sheet sends under the app's ConnectID. It announces nothing on DNS-SD, so it cannot cause
/// the name conflict after which the app's session stores a new one (`WarpSession` on
/// `.nameConflict`); this is defence in depth. A rewrite while a sheet runs under the old
/// ConnectID, or within 2 min of one, waits: the next conflict after that rewrites it.
public enum ConnectIDPolicy {
    /// - Parameters:
    ///   - stored: the ConnectID stored now, if any. The first one is always stored: it replaces
    ///     nothing, and without it every launch would make another.
    ///   - lease: sheet-session.json; nil (missing, corrupt) holds nothing.
    public static func mayReplace(stored: String?, with new: String, lease: SheetLease?, now: Date,
                                  currentBoot: String?) -> Bool {
        guard let stored, stored != new else { return true }
        return lease?.isRecent(now: now, boot: currentBoot) != true
    }
}
