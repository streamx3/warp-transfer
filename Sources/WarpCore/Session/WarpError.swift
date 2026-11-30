// SPDX-License-Identifier: MPL-2.0

import Foundation

public enum WarpError: Error, Sendable, Equatable, LocalizedError {
    case notRunning
    case unknownPeer
    case peerNotOnline
    case unknownTransfer
    case nothingToSend
    /// `SendOptions.reuseKey` was refused, for one of two reasons that need different answers.
    /// Look its id up in `transfers()` to tell which. Listed: this session holds a transfer with
    /// the peer under the key (an outgoing one that has ended is offered again with `retry`).
    /// Not listed: the key is ahead of the clock, so no run in this boot handed it out; offer
    /// under a new key. A key from before a reboot is usually not refused (`SendOptions.reuseKey`).
    case keyNotReusable
    case invalidAddress(String)
    case wrongGroupCode
    case registrationFailed(String)
    case rpcFailed(String)
    case fileError(String)
    case receiveRejected(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning: "The service is not running."
        case .unknownPeer: "That device is not known."
        case .peerNotOnline: "That device is not connected."
        case .unknownTransfer: "That transfer no longer exists."
        case .nothingToSend: "Nothing to send."
        case .keyNotReusable: "That transfer cannot be offered again under its earlier key."
        case .invalidAddress(let a): "Not a usable address: \(a)"
        case .wrongGroupCode: "The other device uses a different group code."
        case .registrationFailed(let s): "Could not reach the device: \(s)"
        case .rpcFailed(let s): "The device did not respond as expected: \(s)"
        case .fileError(let s): s
        case .receiveRejected(let s): "Incoming data was rejected: \(s)"
        }
    }
}
