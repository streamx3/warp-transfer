// SPDX-License-Identifier: MPL-2.0
//
// Part of Warp Transfer, a third-party, Warpinator-compatible app.
// Not affiliated with Linux Mint or the Warpinator developers.

import Foundation
import Network
import Synchronization

/// Whether this device is on a local network the sheet can send over (owner, 2026-12-11): up
/// while a path over Wi-Fi or wired Ethernet is satisfied. Cellular and VPN alone do not count.
/// The sheet does not dial while it is down ("Waiting for Wi-Fi…"), and a pull that stalls or
/// fails while it is down, or within `FileSendEnding.networkCutWindow` after, counts as cut by
/// the network (`FileSendEnding.isNetworkCut`).
///
/// One monitor per interface type, each with that type required: a path over Wi-Fi is satisfied
/// also while the system routes the internet over cellular (a Wi-Fi without internet). Down until
/// the first answer, which comes asynchronously soon after `start` (`firstAnswer`): nothing is
/// dialled before it is known. Thread-safe; `start` once, `cancel` when done.
public final class LocalNetworkWatch: Sendable {
    private struct State {
        var wifi: Bool?
        var wired: Bool?
        /// When the local network last came back after being down.
        var cameBackAt: ContinuousClock.Instant?
        var started = false
    }

    private let state = Mutex(State())
    private let monitors: [NWPathMonitor]
    private let queue = DispatchQueue(label: "com.streamx3.warptransfer.share.localnetwork")

    public init() {
        monitors = [NWPathMonitor(requiredInterfaceType: .wifi), NWPathMonitor(requiredInterfaceType: .wiredEthernet)]
    }

    public func start() {
        let first = state.withLock { s -> Bool in
            defer { s.started = true }
            return !s.started
        }
        guard first else { return }
        for (index, monitor) in monitors.enumerated() {
            monitor.pathUpdateHandler = { [weak self] path in
                self?.record(index == 0 ? .wifi : .wired, satisfied: path.status == .satisfied)
            }
            monitor.start(queue: queue)
        }
    }

    public func cancel() {
        monitors.forEach { $0.cancel() }
    }

    /// Wi-Fi or wired Ethernet is usable now (false before the first answer).
    public var isUp: Bool {
        state.withLock { Self.isUp($0) }
    }

    /// Waits, at most `limit`, until the monitors have said whether the local network is up, so
    /// that the first attempt neither dials before it is known nor shows "Waiting for Wi-Fi…" for
    /// a moment.
    public func firstAnswer(within limit: Duration = .seconds(1)) async {
        let deadline = ContinuousClock.now + limit
        while !state.withLock({ Self.isKnown($0) }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Down now, or back for less than `window`.
    public func wasDown(within window: Duration, now: ContinuousClock.Instant = .now) -> Bool {
        state.withLock { s in
            if !Self.isUp(s) { return true }
            guard let back = s.cameBackAt else { return false }
            return now - back <= window
        }
    }

    enum Kind { case wifi, wired }

    /// One monitor's answer. Internal, so that tests can drive it.
    func record(_ kind: Kind, satisfied: Bool, at now: ContinuousClock.Instant = .now) {
        state.withLock { s in
            // Back only after being known down: the first answer is not a return.
            let wasDown = Self.isKnown(s) && !Self.isUp(s)
            switch kind {
            case .wifi: s.wifi = satisfied
            case .wired: s.wired = satisfied
            }
            if wasDown, Self.isUp(s) { s.cameBackAt = now }
        }
    }

    private static func isUp(_ s: State) -> Bool {
        // Unknown counts as down: with Wi-Fi off, nothing is dialled over cellular or a VPN.
        s.wifi == true || s.wired == true
    }

    /// Up, or both monitors have answered.
    private static func isKnown(_ s: State) -> Bool {
        isUp(s) || (s.wifi != nil && s.wired != nil)
    }
}
