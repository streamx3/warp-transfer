// SPDX-License-Identifier: MPL-2.0

import Foundation

/// Who the app is on the network, published for the sheet, which sends a message under it.
///
/// The sheet never makes or changes an identity: receivers keep a message only from an ident they
/// know, and a second identity would be a second device on every peer for good. Nothing here is
/// secret; the ConnectID is the app's public DNS-SD name.
public struct AppIdentity: Codable, Sendable, Equatable {
    /// What the app has seen of the Local Network permission, which the extension shares with it.
    /// iOS denies an extension silently while the app's is still undecided.
    public enum LocalNetwork: String, Codable, Sendable {
        case unknown, allowed, denied

        /// A value written by a newer build reads as `unknown`.
        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = LocalNetwork(rawValue: raw) ?? .unknown
        }
    }

    /// The two ports the app's session listens on.
    public struct Ports: Sendable, Equatable {
        public var port: UInt16
        public var authPort: UInt16

        public init(port: UInt16, authPort: UInt16) {
            self.port = port
            self.authPort = authPort
        }
    }

    /// The ConnectID the app's session uses now.
    public var connectID: String
    /// The host name the app advertises, which also goes in requests.
    public var hostname: String
    public var displayName: String
    public var localNetwork: LocalNetwork
    /// The TLS and registration ports the app's session was last started with. The sheet binds
    /// the same two, which is what keeps the two processes from running a session at once. The
    /// app clears them while it applies a port change; nil in files written before.
    public var port: UInt16?
    public var authPort: UInt16?

    public init(connectID: String, hostname: String, displayName: String, localNetwork: LocalNetwork,
                port: UInt16? = nil, authPort: UInt16? = nil) {
        self.connectID = connectID
        self.hostname = hostname
        self.displayName = displayName
        self.localNetwork = localNetwork
        self.port = port
        self.authPort = authPort
    }

    /// Both ports, or nil if either is missing or 0: then the sheet does not send files (fail
    /// closed, `.noPorts`).
    public var ports: Ports? {
        guard let port, port != 0, let authPort, authPort != 0 else { return nil }
        return Ports(port: port, authPort: authPort)
    }
}

/// `identity.json`: the app writes it, the extension only reads it.
public struct IdentityFile: Sendable {
    public static let fileName = "identity.json"
    static let schemaVersion = 1

    public let url: URL

    public init(root: URL) {
        url = root.appending(path: Self.fileName, directoryHint: .notDirectory)
    }

    /// nil for a missing, corrupt or newer file, or one without a ConnectID: the sheet then
    /// leaves the share to the app.
    public func read() -> AppIdentity? {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONFile.decoder().decode(File.self, from: data),
              file.v == Self.schemaVersion, !file.connectID.isEmpty
        else { return nil }
        return AppIdentity(connectID: file.connectID, hostname: file.hostname, displayName: file.displayName,
                           localNetwork: file.localNetwork, port: file.port, authPort: file.authPort)
    }

    /// App only. Atomic, so the sheet never reads half a file. Ports that are nil are left out.
    public func write(_ identity: AppIdentity, now: Date = .now) throws {
        let file = File(v: Self.schemaVersion, connectID: identity.connectID, hostname: identity.hostname,
                        displayName: identity.displayName, localNetwork: identity.localNetwork,
                        port: identity.port, authPort: identity.authPort, updatedAt: now)
        try JSONFile.encoder().encode(file).write(to: url, options: .atomic)
    }

    /// v stays 1: the ports are optional, so a file without them still reads (with nil).
    private struct File: Codable {
        var v: Int
        var connectID: String
        var hostname: String
        var displayName: String
        var localNetwork: AppIdentity.LocalNetwork
        var port: UInt16?
        var authPort: UInt16?
        var updatedAt: Date
    }
}
