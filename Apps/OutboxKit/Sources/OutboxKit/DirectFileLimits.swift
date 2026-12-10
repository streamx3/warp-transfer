// SPDX-License-Identifier: MPL-2.0

import Foundation

/// The limits of sending files from the share sheet itself (18.10, step 2), in one place.
///
/// The sheet sends only what the receiver can pull in about 20 s at a rate below every rate
/// measured so far (14.7 MB/s from the sheet, 12 MB/s from the CLI): it must fit a 30 s
/// auto-lock counted from the Send tap, and the ~30 s expiring activity if the user leaves at
/// once. Anything larger goes to the outbox at Send, without touching the network.
public enum DirectFileLimits {
    /// Bytes per second assumed for the estimate. Decimal megabytes: the smaller reading of
    /// "10 MB/s", so a share at the edge goes to the outbox rather than past the lock.
    public static let rate: UInt64 = 10_000_000
    /// The longest estimated pull sent from the sheet.
    public static let maxEstimate: Duration = .seconds(20)
    /// `rate` × `maxEstimate` (whole seconds): 200 MB.
    public static let maxBytes: UInt64 = rate * UInt64(maxEstimate.components.seconds)

    /// The certificate probe (`DirectNote.check`), with no port bound.
    public static let probe: Duration = .seconds(2)
    /// From RegisterService until the receiver must be online.
    public static let online: Duration = .seconds(6)
    /// A StartTransfer within this long shows no waiting screen.
    public static let quickAccept: Duration = .seconds(1)
    /// A pull with no progress for this long is cancelled.
    public static let stall: Duration = .seconds(10)
    /// When the host leaves mid-pull, the pull finishes only if this much or less is left.
    public static let finishIfLeft: Duration = .seconds(10)
    /// How often the sheet renews its lease (and ticks its gate).
    public static let leaseRenew: Duration = .seconds(2)
    /// A lease renewed longer ago than this is not live. Also the gate's frozen gap: a tick
    /// that comes later than this means the sheet was frozen.
    public static let leaseLive: Duration = .seconds(6)
    /// The app takes over a sheet job whose lease has not been renewed for this long: twice
    /// upstream's 10 s + 5 s keepalive (src/remote.py:212-228).
    public static let takeover: Duration = .seconds(30)
    /// CancelTransferOpRequest from the sheet.
    public static let cancelRPC: Duration = .seconds(2)
    /// Teardown before `completeRequest`; past it, `abortNow()` first.
    public static let teardown: Duration = .seconds(3)
    /// How long the app waits on a live lease before starting its session anyway.
    public static let appWait: Duration = .seconds(60)
    /// How often the app looks at a live lease while it waits; net.released wakes it sooner.
    public static let appPoll: Duration = .milliseconds(250)
    /// How often the app posts net.wanted again while a lease stays live (`AppStartGate.asksForNetwork`).
    public static let appAskAgain: Duration = .seconds(1)
    /// The app's first retry of a start that failed while a sheet may have held the ports; each
    /// next one waits twice as long.
    public static let appFirstRetry: Duration = .seconds(2)
    /// The app stops retrying a failed start this long after the first failure.
    public static let appRetryWindow: Duration = .seconds(60)
    /// A lease renewed or released less than this long ago is recent: the app then retries a
    /// failed start, and keeps its stored ConnectID (`SheetLease.isRecent`).
    public static let recentLease: Duration = .seconds(120)
    /// How often the app sweeps sheet/ while a job is there or a takeover was cut short.
    public static let sheetSweep: Duration = .seconds(10)
    /// While the sheet is on screen, how often it tries again a device that did not answer, did not
    /// come online, or refused the offer call (owner's rule, 2026-12-10: the share goes from the
    /// sheet, never "tap the notification").
    public static let retryEvery: Duration = .seconds(3)
    /// While the sheet is on screen, how often it looks again at another sheet's lease or an app
    /// that stays on the network.
    public static let waitForAppEvery: Duration = .seconds(1)
    /// How long the sheet waits for the app, asked to leave the network, to say it has
    /// (`OutboxSignal.appLeftNetwork`) before it decides the route again.
    public static let appLeave: Duration = .milliseconds(2500)

    /// E: how long the receiver is assumed to take to pull `bytes`.
    public static func estimate(forBytes bytes: UInt64) -> Duration {
        .seconds(bytes / rate) + .nanoseconds(Int64(bytes % rate) * Int64(1_000_000_000 / rate))
    }

    /// Whether E is at most `maxEstimate`. Exact, in integers: 200,000,000 bytes fits, one more
    /// does not.
    public static func fits(bytes: UInt64) -> Bool {
        bytes <= maxBytes
    }
}

extension Duration {
    /// For comparisons with `Date` intervals.
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
