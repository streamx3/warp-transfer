// SPDX-License-Identifier: MPL-2.0

import Foundation

/// When the apps offer the device actions that close a device's channel: Reconnect
/// (`WarpSession.reconnect`) and Forget Device (`WarpSession.forget`). Closing it cuts a receive
/// running over it and fails the offers still waiting on it (`WarpSession.closeLink`), so neither
/// is offered while a transfer with the device is under way. One rule for every place that
/// offers them (the menu bar, the device page, the sidebar), so that they cannot drift apart.
public enum DeviceActions {
    /// Why something that closes `peer`'s channel must wait, nil if nothing stands in the way: a
    /// transfer with it is active (`TransferState.isActive`: being worked out, waiting for an
    /// answer, or under way), or `shareBeingSent`, which the iOS app passes for a share of its
    /// outbox that is being claimed, offered or sent to the device.
    public static func busyReason(with peer: ConnectID, transfers: some Sequence<TransferSnapshot>,
                                  shareBeingSent: Bool = false) -> String? {
        if transfers.contains(where: { $0.id.peer == peer && $0.state.isActive }) {
            return "a transfer with it is under way"
        }
        if shareBeingSent { return "a share for it is being sent" }
        return nil
    }

    /// Why Reconnect is not offered for a device in `state` now, nil if it is. An online device
    /// needs none, and none is offered while `busy` (`busyReason`). A device stuck awaiting duplex
    /// with nothing in flight can always be tried again.
    public static func reconnectBlocker(state: PeerState, busy: String?) -> String? {
        if state == .online { return "it is online" }
        return busy
    }
}
