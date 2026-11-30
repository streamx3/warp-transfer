// SPDX-License-Identifier: MPL-2.0

import Foundation

/// One device as the app last saw it. The sheet lists these; it never talks to the network.
public struct PeerEntry: Codable, Sendable, Equatable, Identifiable {
    public enum LastState: String, Codable, Sendable {
        case online, wrongGroupCode, other

        /// A state written by a newer build reads as `other` rather than losing the whole file.
        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = LastState(rawValue: raw) ?? .other
        }
    }

    /// The peer's ConnectID string.
    public var id: String
    public var title: String
    public var hostname: String
    public var address: String?
    public var isManual: Bool
    /// Whether the device takes text messages; if not, text goes out as a file.
    public var acceptsText: Bool
    public var lastState: LastState
    public var lastOnlineAt: Date?
    public var lastUsedAt: Date?

    public init(id: String, title: String, hostname: String, address: String? = nil, isManual: Bool = false,
                acceptsText: Bool = true, lastState: LastState = .other, lastOnlineAt: Date? = nil,
                lastUsedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.hostname = hostname
        self.address = address
        self.isManual = isManual
        self.acceptsText = acceptsText
        self.lastState = lastState
        self.lastOnlineAt = lastOnlineAt
        self.lastUsedAt = lastUsedAt
    }
}

/// `peers.json`: the app writes it (debounced), the extension reads it.
public struct PeerDirectory: Sendable {
    public static let fileName = "peers.json"
    public static let maxEntries = 32
    static let schemaVersion = 1

    public let url: URL

    public init(root: URL) {
        url = root.appending(path: Self.fileName, directoryHint: .notDirectory)
    }

    /// The saved devices in display order. A missing, corrupt or newer file reads as no devices:
    /// the sheet then offers "Choose in Warp Core", and the app rewrites the file soon.
    public func load() -> [PeerEntry] {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONFile.decoder().decode(File.self, from: data),
              file.v == Self.schemaVersion
        else { return [] }
        return Self.arranged(file.peers)
    }

    /// Writes `peers` atomically, in display order, one entry per id, at most `maxEntries`.
    public func save(_ peers: [PeerEntry]) throws {
        let file = File(v: Self.schemaVersion, peers: Self.arranged(peers))
        try JSONFile.encoder().encode(file).write(to: url, options: .atomic)
    }

    /// Last used first, then last online; devices never used or seen go last, by title. Keeps
    /// the first entry for each id and the first `maxEntries` entries.
    public static func arranged(_ peers: [PeerEntry]) -> [PeerEntry] {
        let sorted = peers.enumerated().sorted { a, b in
            if let order = descending(a.element.lastUsedAt, b.element.lastUsedAt) { return order }
            if let order = descending(a.element.lastOnlineAt, b.element.lastOnlineAt) { return order }
            if a.element.title != b.element.title { return a.element.title < b.element.title }
            return a.offset < b.offset
        }
        var seen = Set<String>()
        return Array(sorted.map(\.element).filter { seen.insert($0.id).inserted }.prefix(maxEntries))
    }

    /// Whether `a` sorts before `b` with the later date first and nil last; nil if they tie.
    private static func descending(_ a: Date?, _ b: Date?) -> Bool? {
        switch (a, b) {
        case let (a?, b?): a == b ? nil : a > b
        case (.some, nil): true
        case (nil, .some): false
        case (nil, nil): nil
        }
    }

    private struct File: Codable {
        var v: Int
        var peers: [PeerEntry]
    }
}
