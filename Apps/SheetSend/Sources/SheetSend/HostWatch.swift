// SPDX-License-Identifier: MPL-2.0
//
// Part of Warp Transfer, a third-party, Warpinator-compatible app.
// Not affiliated with Linux Mint or the Warpinator developers.

/// The share sheet's host app, as its NSExtensionHost* notifications tell, and what a send of
/// files from the sheet does on each (vault 18.10, step 2: flow steps 7-8, failure rows 16-17).
///
/// - The host leaving (DidEnterBackground: Home, the lock, an app switch) hands the share to the
///   app. While the expiring activity holds the time, gently (`FileSend.handOff`: the offer is
///   withdrawn with a CancelTransferOpRequest, and a pull with little left finishes). Without it
///   the sheet may be suspended at once, so at once (`FileSend.handOffNow`).
/// - A resign-active alone (Control Center, a call) changes nothing while the activity holds the
///   time; without it, the same as leaving, at once.
/// - A share of files starts from the sheet only while the host is active: from the start, or
///   since its last DidBecomeActive, with no WillResignActive or DidEnterBackground after it.
///   Send can be tapped while staging still runs, and staging finishes under its own activity
///   after the host has resigned active or gone. The resign-active that would have handed the
///   share off came before there was a send, and none comes again while the host stays
///   inactive; and if the send's own activity is then refused, nothing holds the time at all.
///   So that share goes to the app instead.
public struct HostWatch: Sendable, Equatable {
    public enum Event: Sendable, Equatable {
        case willResignActive, didEnterBackground, willEnterForeground, didBecomeActive
    }

    public enum Action: Sendable, Equatable {
        case none
        /// `FileSend.handOff`: the activity holds the time.
        case handOff(FileSend.HandOff)
        /// `FileSend.handOffNow`: nothing holds the time.
        case handOffNow(FileSend.HandOff)
    }

    /// The host is active: no WillResignActive or DidEnterBackground since the start, or since
    /// its last DidBecomeActive. WillEnterForeground alone does not make it so.
    public private(set) var isActive = true

    /// The host went to the background and has not come back.
    public private(set) var inBackground = false

    public init() {}

    /// Notes the event, and returns what a send of files running now does. `activityHeld` is
    /// whether the send's expiring activity holds extra time now.
    public mutating func record(_ event: Event, activityHeld: Bool) -> Action {
        switch event {
        case .willResignActive:
            isActive = false
            return activityHeld ? .none : .handOffNow(.resignedActive)
        case .didEnterBackground:
            isActive = false
            inBackground = true
            return activityHeld ? .handOff(.hostLeft) : .handOffNow(.hostLeft)
        case .willEnterForeground:
            // On its way back, and still inactive until DidBecomeActive.
            inBackground = false
            return .none
        case .didBecomeActive:
            isActive = true
            inBackground = false
            return .none
        }
    }

    /// Whether a share of files may start from the sheet now: only while the host is active.
    public var mayStartFileSend: Bool { isActive && !inBackground }
}
