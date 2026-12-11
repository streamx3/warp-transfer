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
    /// Added by address rather than found by discovery: by the user, or by a RegisterService
    /// call, which anyone can send.
    public var isManual: Bool
    /// Added by the user by address (`WarpSession.connect(toAddress:)`) in this run. Unlike
    /// `isManual`, never set by a registration someone else sent.
    public var isUserAdded: Bool
    /// The kind of device the peer's TXT `device-type` states (this port's addition); nil when it
    /// states none, or was not found by discovery.
    public var statedKind: DeviceKind?
    /// The SRV target its DNS-SD record resolved to; nil when not found by discovery.
    public var srvTarget: String?
    /// Its TXT says it keeps the items it finished when a transfer is cut (`keeps-finished`,
    /// this port's addition); false when it says nothing, or was not found by discovery.
    public var keepsFinishedItems: Bool

    public init(id: ConnectID, hostname: String, displayName: String = "", userName: String = "",
                address: String? = nil, apiVersion: String = "2", state: PeerState = .online,
                acceptsText: Bool = true, isManual: Bool = false, port: UInt16 = 42000, authPort: UInt16 = 42001,
                statedKind: DeviceKind? = nil, srvTarget: String? = nil, isUserAdded: Bool = false,
                keepsFinishedItems: Bool = false) {
        self.id = id; self.hostname = hostname; self.displayName = displayName; self.userName = userName
        self.address = address; self.apiVersion = apiVersion; self.state = state
        self.acceptsText = acceptsText; self.isManual = isManual
        self.port = port; self.authPort = authPort
        self.statedKind = statedKind; self.srvTarget = srvTarget
        self.isUserAdded = isUserAdded
        self.keepsFinishedItems = keepsFinishedItems
    }
}

// What the apps show for a peer. Display only: `hostname` stays the TXT or certificate value that
// dialling and DirectRoute's certificate check use.
extension PeerSnapshot {
    /// What kind of device it is: stated by the device, or guessed (`DeviceType.resolve`).
    public var deviceType: DeviceType? {
        DeviceType.resolve(stated: statedKind, srvTarget: srvTarget, hostname: hostname)
    }

    /// The host name its SRV target gives ("Andrews-iPhone"), if that says something.
    public var networkHost: String? { DeviceNames.networkHost(srvTarget: srvTarget, ident: id.rawValue) }

    /// The host name to show: the advertised one, unless it is a placeholder such as our iOS
    /// app's "iOS-device"; then the one its SRV target gives; else none.
    public var shownHost: String? {
        if !DeviceNames.isPlaceholderHost(hostname) { return TerminalText.sanitized(hostname) }
        return networkHost
    }

    /// Best label for UI: the peer's own name once connected, else the host name, else its kind.
    /// "Unknown" is what upstream's GLib gives for an empty real name, and upstream does not show
    /// it either (src/util.py:680-685). All names are chosen by the peer, so controls and bidi
    /// overrides are shown as visible escapes: a name must not reorder or break the text around it.
    public var title: String {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = [name == "Unknown" ? "" : name, shownHost ?? "", statedKind?.label ?? "", hostname, id.rawValue]
        let first = candidates.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? id.rawValue
        return TerminalText.sanitized(first)
    }

    /// The SF Symbol for its kind; a generic computer when the kind is not known.
    public var symbolName: String { deviceType?.kind.symbolName ?? "desktopcomputer" }

    /// "host · type" under `title`, with the parts that only repeat it left out. May be "".
    public func machineLine(title: String) -> String {
        DeviceNames.machineLine(title: title, host: shownHost, type: deviceType?.kind.label)
    }

    /// "thinkbook · Linux" under its own title.
    public var machineLine: String { machineLine(title: title) }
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
    /// Outgoing only: the latest attempt handed every piece to gRPC. Set before the receiver has
    /// them, and whether the stream then ended normally or not. A send that ended without it was
    /// cut before its end was written: the receiver cannot have kept it all, and both our
    /// receivers and upstream remove what they had of an item cut short. One that ended with it
    /// but not `deliveryConfirmed` may have arrived.
    public var allWritten: Bool
    /// Outgoing only: `.finished` by an exact rule, as far as the receiver's gRPC lets this side
    /// tell. Either the receiver is grpc-core 1.48 or later (upstream Warpinator 2.x) and its
    /// window updates showed that its app had taken every piece before the trailers went out,
    /// or it is gRPC Swift (our apps; also a client that names no user-agent), which reads on
    /// after the connection ends, and its TCP stack acknowledged everything after the trailers.
    ///
    /// False for a send `.finished` only by a best-effort settle: any other receiver (grpc-java,
    /// so Warpinator for Android, older grpc-core, anything unknown) gets its trailers once
    /// everything is written, and the send is finished once its TCP stack has acknowledged
    /// everything and a pause computed from what its app may not have read has passed
    /// (`Delivery.settle(for:)`). Nothing on the wire tells whether its app has written it all,
    /// so a caller that must not claim more than it knows (the share sheet's "Sent") says "Not
    /// confirmed; it may have arrived" for such a send. A send that cannot be followed at all
    /// fails rather than finishing.
    public var deliveryConfirmed: Bool

    public init(id: TransferID, direction: TransferDirection, peerName: String, title: String,
                mimeType: String = "application/octet-stream", topLevelNames: [String] = [], itemCount: UInt64 = 1,
                totalBytes: UInt64 = 0, bytesTransferred: UInt64 = 0, state: TransferState,
                startedAt: Date = Date(), wouldOverwrite: Bool = false, insufficientSpace: Bool = false,
                savedItems: [URL] = [], bytesPerSecond: Double = 0, allWritten: Bool = false,
                deliveryConfirmed: Bool = false) {
        self.id = id; self.direction = direction; self.peerName = peerName; self.title = title
        self.mimeType = mimeType; self.topLevelNames = topLevelNames; self.itemCount = itemCount
        self.totalBytes = totalBytes; self.bytesTransferred = bytesTransferred; self.state = state
        self.startedAt = startedAt; self.wouldOverwrite = wouldOverwrite
        self.insufficientSpace = insufficientSpace; self.savedItems = savedItems; self.bytesPerSecond = bytesPerSecond
        self.allWritten = allWritten; self.deliveryConfirmed = deliveryConfirmed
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
