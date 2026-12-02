// SPDX-License-Identifier: MPL-2.0

import Foundation
import os

/// Asks for time to finish staging if the host app goes to the background.
///
/// An extension has no `beginBackgroundTask`; `performExpiringActivity` is the substitute (about
/// 30 s, not guaranteed). The system runs the block once to start the activity, which lasts until
/// the block returns, and again with `expired` when the time is up. The first call therefore
/// waits until `end()` or the expiry.
final class StagingActivity: Sendable {
    private enum State: Sendable { case idle, running, refused, ended }

    private let state = OSAllocatedUnfairLock(initialState: State.idle)
    private let release = DispatchSemaphore(value: 0)

    /// `onExpire` runs on a system queue, only if the time ran out while the activity was held,
    /// and before the process may be suspended: do the bookkeeping there, synchronously.
    func begin(reason: String, onExpire: @escaping @Sendable () -> Void) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { [self] expired in
            if expired {
                let wasRunning = state.withLock { state -> Bool in
                    guard state == .running else { return false }
                    state = .ended
                    return true
                }
                if wasRunning {
                    Diagnostics.phase("activity expired")
                    onExpire()
                } else {
                    // Refused at the start, or already ended. The sheet is on screen, so the work
                    // goes on; it just has no extra time if the host leaves.
                    state.withLock { if $0 == .idle { $0 = .refused } }
                    Diagnostics.phase("activity not granted")
                }
                release.signal()
                return
            }
            let started = state.withLock { state -> Bool in
                guard state == .idle else { return false }
                state = .running
                return true
            }
            if started { release.wait() }
        }
    }

    /// Whether the activity holds extra time now: false before the system has started it, once
    /// it was refused ("activity not granted"), and after it ended or expired. Without it, the
    /// sheet may be suspended as soon as its host resigns active.
    var isHeld: Bool {
        state.withLock { $0 == .running }
    }

    /// Lets the activity go. Safe to call more than once, and before the block has run.
    func end() {
        let wasHeld = state.withLock { state -> Bool in
            defer { state = .ended }
            return state != .ended
        }
        if wasHeld { release.signal() }
    }
}
