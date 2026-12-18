// SPDX-License-Identifier: MPL-2.0

import Foundation

public struct WarpConfiguration: Sendable {
    /// Shared secret for the group. The default "Warpinator" works but is not a secret; the
    /// session then refuses to auto-accept anything.
    public var groupCode: String
    /// Shown to peers as our name (deployed peers show it as the "display name").
    public var displayName: String
    /// Account-style name; deployed peers show it in smaller print, as "user@host".
    public var userName: String
    /// Host name advertised in discovery and put in the certificate CN.
    public var hostname: String
    /// What kind of machine this is, advertised in discovery as TXT `device-type` (this port's
    /// addition; peers that do not know the key ignore it). Nil advertises nothing.
    public var deviceKind: DeviceKind?
    /// TLS service port (TCP). Deployed peers default to 42000.
    public var port: UInt16
    /// Plaintext certificate/registration port (TCP). Deployed peers default to 42001.
    public var authPort: UInt16
    /// Where received items go.
    public var downloadDirectory: URL
    /// Accept offers without asking. Ignored with the default group code.
    public var autoAccept: Bool
    /// Accept offers from these devices without asking, as `autoAccept` does for every device.
    /// Ignored with the default group code too. A device is known by the id it registers with,
    /// which only the group code protects. Changed at runtime by `WarpSession.setAutoAcceptPeers`.
    public var autoAcceptPeers: Set<ConnectID>
    /// When incoming names exist already: replace them (true) or save under a new name (false).
    public var overwriteExisting: Bool
    /// Ask peers for per-chunk zlib. Both sides must want it.
    public var preferCompression: Bool
    /// Size of each file block sent. Deployed peers use 1 MiB; the hard ceiling is ~4 MiB.
    public var blockSize: Int
    /// Publish and browse via DNS-SD. Off for tests and for manual-only setups.
    public var useDiscovery: Bool
    /// Override the addresses put in the certificate and announced (tests, unusual setups).
    public var addressOverride: [IPAddress]?
    /// Bind address for both servers (tests: "127.0.0.1"). nil = each address of the interfaces
    /// `networkScope` allows, and nothing else.
    public var bindAddress: String?
    /// The kinds of network the session listens, announces, browses and dials on: `.local` by
    /// default. VPN and carrier networks only when the user turned them on, and never with the
    /// default group code (`allowedNetworkScope`).
    public var networkScope: NetworkScope
    /// Seconds for each half of the discovery flush dance (3 on deployed peers).
    public var flushDelay: Double
    /// Keep free on the destination volume, in bytes, beyond each offer's size.
    public var minimumFreeSpace: UInt64
    /// Take offers and text messages from peers. Off for a session that only sends and is about to
    /// go (the iOS share sheet's): an offer or a note left there would vanish with it, so both are
    /// refused with UNAVAILABLE "not receiving" (`WarpSession.notReceiving`) and nothing is kept.
    ///
    /// What the sender shows depends on the sender. This core fails the send, or the note, at
    /// once, and `DirectNote` counts the note as refused. Upstream marks a note failed at once
    /// too, but it makes its offer call on a thread pool and never looks at the answer
    /// (src/remote.py:338-344, 640-643): its row stays "Waiting for approval" until it sees this
    /// session go, and then fails as "Connection has been lost" (src/remote.py:662-671).
    public var acceptsIncoming: Bool
    /// Restart when this device's addresses change, so that the certificate names the new ones.
    /// A restart makes a new certificate and binds the ports again, which a short-lived session
    /// holding another process's ports (the share sheet's) must not do: with this off, the change
    /// is reported on `WarpSession.addressChanges` instead, and the caller decides.
    public var restartsOnNetworkChange: Bool
    /// Where finished transfers add their throughput (`LinkHistory`), for estimates of later ones;
    /// nil records nothing. Set after `init`.
    public var linkHistory: URL? = nil

    public init(groupCode: String,
                displayName: String,
                userName: String = NSUserName(),
                hostname: String = HostName.current(),
                deviceKind: DeviceKind? = DeviceKind.current,
                port: UInt16 = 42000,
                authPort: UInt16 = 42001,
                downloadDirectory: URL,
                autoAccept: Bool = false,
                autoAcceptPeers: Set<ConnectID> = [],
                overwriteExisting: Bool = false,
                preferCompression: Bool = true,
                blockSize: Int = 1 << 20,
                useDiscovery: Bool = true,
                addressOverride: [IPAddress]? = nil,
                bindAddress: String? = nil,
                flushDelay: Double = 3,
                minimumFreeSpace: UInt64 = 64 << 20,
                acceptsIncoming: Bool = true,
                restartsOnNetworkChange: Bool = true,
                networkScope: NetworkScope = .local) {
        self.groupCode = groupCode
        self.displayName = displayName
        self.userName = userName
        self.hostname = hostname
        self.deviceKind = deviceKind
        self.port = port
        self.authPort = authPort == port ? port &+ 1 : authPort
        self.downloadDirectory = downloadDirectory
        self.autoAccept = autoAccept
        self.autoAcceptPeers = autoAcceptPeers
        self.overwriteExisting = overwriteExisting
        self.preferCompression = preferCompression
        self.blockSize = min(max(blockSize, 4096), 4094 * 1024)
        self.useDiscovery = useDiscovery
        self.addressOverride = addressOverride
        self.bindAddress = bindAddress
        self.flushDelay = flushDelay
        self.minimumFreeSpace = minimumFreeSpace
        self.acceptsIncoming = acceptsIncoming
        self.restartsOnNetworkChange = restartsOnNetworkChange
        self.networkScope = networkScope
    }

    public var isInsecureGroupCode: Bool { GroupKey(code: groupCode).isInsecureDefault }

    /// The scope the session uses: `networkScope`, but only the local network while the group code
    /// is the insecure default, which anyone outside could know.
    public var allowedNetworkScope: NetworkScope { isInsecureGroupCode ? .local : networkScope }
}

/// The few values that must survive restarts.
public protocol WarpStateStore: Sendable {
    func loadConnectID() -> ConnectID?
    func saveConnectID(_ id: ConnectID)
    /// Flips on every launch; see `DNSSDDiscovery.Advertisement.alternateKeyOrder`.
    func nextAnnouncementVariant() -> Bool
}

/// `UserDefaults`-backed store, for the apps and the CLI.
public final class DefaultsStateStore: WarpStateStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix: String

    public init(defaults: UserDefaults = .standard, prefix: String = "warptransfer.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    public func loadConnectID() -> ConnectID? {
        defaults.string(forKey: prefix + "connectID").map(ConnectID.init(rawValue:))
    }

    public func saveConnectID(_ id: ConnectID) {
        defaults.set(id.rawValue, forKey: prefix + "connectID")
    }

    public func nextAnnouncementVariant() -> Bool {
        let next = !defaults.bool(forKey: prefix + "announceVariant")
        defaults.set(next, forKey: prefix + "announceVariant")
        return next
    }
}

/// Keeps nothing between runs. For tests.
public final class EphemeralStateStore: WarpStateStore, @unchecked Sendable {
    private let lock = NSLock()
    private var id: ConnectID?
    private var variant = false
    public init(id: ConnectID? = nil) { self.id = id }
    public func loadConnectID() -> ConnectID? { lock.withLock { id } }
    public func saveConnectID(_ id: ConnectID) { lock.withLock { self.id = id } }
    public func nextAnnouncementVariant() -> Bool { lock.withLock { variant.toggle(); return variant } }
}
