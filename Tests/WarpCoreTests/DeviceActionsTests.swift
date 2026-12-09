// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import WarpCore

/// When Reconnect and Forget Device are offered (`DeviceActions`).
@Suite struct DeviceActionsTests {
    static let peer = ConnectID(rawValue: "LAPTOP-000000000000000000000001")
    static let other = ConnectID(rawValue: "LAPTOP-000000000000000000000002")

    static func transfer(_ state: TransferState, _ direction: TransferDirection = .incoming,
                         with peer: ConnectID = peer, key: UInt64 = 1) -> TransferSnapshot {
        TransferSnapshot(id: TransferID(peer: peer, key: key), direction: direction, peerName: "Laptop",
                         title: "photo.jpg", state: state)
    }

    static func reconnect(_ state: PeerState, _ transfers: [TransferSnapshot], shareBeingSent: Bool = false) -> String? {
        DeviceActions.reconnectBlocker(
            state: state,
            busy: DeviceActions.busyReason(with: peer, transfers: transfers, shareBeingSent: shareBeingSent))
    }

    /// The finding of 2026-12-09: a device awaiting duplex with a receive running over its
    /// channel, or an offer waiting on it. Reconnect closes the channel, which cuts the receive
    /// and fails the offer; it is not offered until they have ended.
    @Test(arguments: [TransferState.transferring, .waitingForPermission, .calculating])
    func notWhileATransferIsUnderWay(state: TransferState) {
        for direction in [TransferDirection.incoming, .outgoing] {
            let blocker = Self.reconnect(.awaitingDuplex, [Self.transfer(state, direction)])
            #expect(blocker == "a transfer with it is under way", "\(state) \(direction)")
        }
        #expect(Self.reconnect(.connecting, [Self.transfer(state)]) != nil)
        #expect(Self.reconnect(.unreachable("connection lost"), [Self.transfer(state)]) != nil)
    }

    @Test func notWhileAShareIsBeingSent() {
        #expect(Self.reconnect(.awaitingDuplex, [], shareBeingSent: true) == "a share for it is being sent")
    }

    /// A link stuck awaiting duplex with nothing in flight can be tried again; ended transfers and
    /// another device's do not count.
    @Test func aStuckLinkWithNothingInFlightCanBeRetried() {
        let ended = [Self.transfer(.finished, key: 1), Self.transfer(.failed("Connection lost"), key: 2),
                     Self.transfer(.cancelledBySender, key: 3), Self.transfer(.stoppedByReceiver, key: 4)]
        let elsewhere = [Self.transfer(.transferring, with: Self.other, key: 5)]
        for state in [PeerState.awaitingDuplex, .connecting, .unreachable("timed out"), .offline, .wrongGroupCode] {
            #expect(Self.reconnect(state, ended + elsewhere) == nil, "\(state)")
        }
    }

    @Test func notForAnOnlineDevice() {
        #expect(Self.reconnect(.online, []) == "it is online")
    }
}
