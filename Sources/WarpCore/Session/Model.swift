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
    /// TLS service port.
    public var port: UInt16
    /// Registration (certificate) port; 0 for a v1 peer, which has none.
    public var authPort: UInt16
    public var apiVersion: String
    public var state: PeerState
    public var acceptsText: Bool
    /// Added by address rather than found by discovery.
    public var isManual: Bool

    /// Best label for UI. Both names are chosen by the peer, so controls and bidi overrides are
    /// shown as visible escapes: a name must not reorder or break the text around it.
    public var title: String { TerminalText.sanitized(displayName.isEmpty ? hostname : displayName) }

    public init(id: ConnectID, hostname: String, displayName: String = "", userName: String = "",
                address: String? = nil, apiVersion: String = "2", state: PeerState = .online,
                acceptsText: Bool = true, isManual: Bool = false, port: UInt16 = 42000, authPort: UInt16 = 42001) {
        self.id = id; self.hostname = hostname; self.displayName = displayName; self.userName = userName
        self.address = address; self.apiVersion = apiVersion; self.state = state
        self.acceptsText = acceptsText; self.isManual = isManual
        self.port = port; self.authPort = authPort
    }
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

    public init(peer: ConnectID, key: UInt64) { self.peer = peer; self.key = key }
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

    public init(id: TransferID, direction: TransferDirection, peerName: String, title: String,
                mimeType: String = "application/octet-stream", topLevelNames: [String] = [], itemCount: UInt64 = 1,
                totalBytes: UInt64 = 0, bytesTransferred: UInt64 = 0, state: TransferState,
                startedAt: Date = Date(), wouldOverwrite: Bool = false, insufficientSpace: Bool = false,
                savedItems: [URL] = [], bytesPerSecond: Double = 0) {
        self.id = id; self.direction = direction; self.peerName = peerName; self.title = title
        self.mimeType = mimeType; self.topLevelNames = topLevelNames; self.itemCount = itemCount
        self.totalBytes = totalBytes; self.bytesTransferred = bytesTransferred; self.state = state
        self.startedAt = startedAt; self.wouldOverwrite = wouldOverwrite
        self.insufficientSpace = insufficientSpace; self.savedItems = savedItems; self.bytesPerSecond = bytesPerSecond
    }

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

    public init(id: UUID = UUID(), peer: ConnectID, direction: TransferDirection, text: String, date: Date = Date()) {
        self.id = id; self.peer = peer; self.direction = direction; self.text = text; self.date = date
    }
}

public enum ServiceStatus: Sendable, Hashable {
    case stopped
    case starting
    /// Servers listening; discovery announcement may still be in its flush phase.
    case running(addresses: [String])
    /// The system refused local network access (iOS/macOS privacy setting). The user has to
    /// allow it in Settings; the app cannot ask again.
    case localNetworkDenied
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
