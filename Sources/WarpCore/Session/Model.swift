// SPDX-License-Identifier: MPL-2.0

import Foundation

// Public value types the apps and the CLI observe. Everything here is a snapshot: the
// session owns the live state and publishes copies through `WarpSession.events`.

public enum PeerState: Sendable, Hashable {
    /// Seen on the network; fetching its certificate and opening a channel.
    case connecting
    /// Our channel is up; waiting for the peer to open its channel back to us.
    case awaitingDuplex
    case online
    /// Could not connect, or the connection dropped. Retrying in the background.
    case unreachable(String)
    /// Its certificate did not open with our group code.
    case wrongGroupCode
    /// No longer visible on the network.
    case offline
}

public struct PeerSnapshot: Sendable, Hashable, Identifiable {
    public let id: ConnectID
    /// Host name from discovery or registration (TXT `hostname`).
    public var hostname: String
    /// What the peer calls itself (its user's full name, usually), once connected.
    public var displayName: String
    public var userName: String
    public var address: String?
    public var apiVersion: String
    public var state: PeerState
    public var acceptsText: Bool
    /// Added by address rather than found by discovery.
    public var isManual: Bool

    /// Best label for UI.
    public var title: String { displayName.isEmpty ? hostname : displayName }
}

public enum TransferDirection: Sendable, Hashable {
    case outgoing
    case incoming
}

public enum TransferState: Sendable, Hashable {
    case calculating
    case waitingForPermission
    case transferring
    case finished
    /// Completed, but something was off (fewer items than offered, a skipped symlink...).
    case finishedWithWarning(String)
    case cancelledBySender
    case cancelledByReceiver
    case stoppedBySender
    case stoppedByReceiver
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .calculating, .waitingForPermission, .transferring: true
        default: false
        }
    }
}

public struct TransferID: Sendable, Hashable, CustomStringConvertible {
    public let peer: ConnectID
    /// The operation key both machines use for this transfer.
    public let key: UInt64
    public var description: String { "\(peer.rawValue)/\(key)" }
}

public struct TransferSnapshot: Sendable, Hashable, Identifiable {
    public let id: TransferID
    public var direction: TransferDirection
    public var peerName: String
    /// File name when a single item is offered, otherwise a summary such as "5 files".
    public var title: String
    public var mimeType: String
    public var topLevelNames: [String]
    public var itemCount: UInt64
    /// The sender's estimate; payload may be smaller (it counts directory and allocation sizes).
    public var totalBytes: UInt64
    public var bytesTransferred: UInt64
    public var state: TransferState
    public var startedAt: Date
    /// Incoming only: some of the top-level names already exist in the destination.
    public var wouldOverwrite: Bool
    /// Incoming only: the free-space check failed.
    public var insufficientSpace: Bool
    /// Incoming only, once finished: where the items landed (names may have been made unique).
    public var savedItems: [URL]
    /// Rolling average since the transfer started.
    public var bytesPerSecond: Double

    public var progress: Double {
        guard totalBytes > 0 else { return state == .finished ? 1 : 0 }
        return min(1, Double(bytesTransferred) / Double(totalBytes))
    }
}

public struct TextNote: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let peer: ConnectID
    public let direction: TransferDirection
    public let text: String
    public let date: Date
}

public enum ServiceStatus: Sendable, Hashable {
    case stopped
    case starting
    /// Servers listening; discovery announcement may still be in its flush phase.
    case running(addresses: [String])
    case failed(String)
}

public enum WarpEvent: Sendable {
    case status(ServiceStatus)
    case peer(PeerSnapshot)
    case peerRemoved(ConnectID)
    case transfer(TransferSnapshot)
    case transferRemoved(TransferID)
    case text(TextNote)
    /// Diagnostic line, for logs and the CLI.
    case log(String)
}
