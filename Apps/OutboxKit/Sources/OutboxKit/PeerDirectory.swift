// SPDX-License-Identifier: MPL-2.0

import Foundation

/// One device as the app last saw it. The sheet lists these, and may send a text or a link to one
/// directly (`directRoute`).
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
    /// TLS service port, registration port and api version, as the app last saw them. Absent in
    /// files written before the sheet could send by itself.
    public var port: UInt16?
    public var authPort: UInt16?
    public var apiVersion: String?
    /// How the sheet shows the device, rendered by the app with WarpCore's rules: the host name
    /// to show ("" when there is none to show), the line under the title ("thinkbook · Linux",
    /// may be ""), and the SF Symbol. Nil in files written before device types; `hostname` stays
    /// the raw name that `directRoute` checks the certificate against.
    public var host: String?
    public var machine: String?
    public var symbol: String?
    /// The device type's label ("Linux"; "" when not known). The sheet does not show it: the app
    /// keeps it to redraw `machine` when a snapshot leaves the type as it was (`take(_:isOnline:)`).
    public var kind: String?
    /// When the app first saved the device: what a device never online and never used expires
    /// by (`lastActivity`). Nil in files written before expiry; the app stamps those entries
    /// when it reads them.
    public var addedAt: Date?
    /// The user added the device by its address, as opposed to it being found by discovery or
    /// registering itself, which anyone can do (`isManual` covers both). Nil in older files,
    /// where `isManual` stands in.
    public var isUserAdded: Bool?
    /// The device announces that it keeps the items it finished when a transfer is cut (TXT
    /// `keeps-finished`, `PeerSnapshot.keepsFinishedItems`), so a resend need carry only the
    /// rest. Taken from what discovery found; nil in older files, read as false.
    public var keepsFinishedItems: Bool?

    public init(id: String, title: String, hostname: String, address: String? = nil, isManual: Bool = false,
                acceptsText: Bool = true, lastState: LastState = .other, lastOnlineAt: Date? = nil,
                lastUsedAt: Date? = nil, port: UInt16? = nil, authPort: UInt16? = nil, apiVersion: String? = nil,
                host: String? = nil, machine: String? = nil, symbol: String? = nil, kind: String? = nil,
                addedAt: Date? = nil, isUserAdded: Bool? = nil, keepsFinishedItems: Bool? = nil) {
        self.id = id
        self.title = title
        self.hostname = hostname
        self.address = address
        self.isManual = isManual
        self.acceptsText = acceptsText
        self.lastState = lastState
        self.lastOnlineAt = lastOnlineAt
        self.lastUsedAt = lastUsedAt
        self.port = port
        self.authPort = authPort
        self.apiVersion = apiVersion
        self.host = host
        self.machine = machine
        self.symbol = symbol
        self.kind = kind
        self.addedAt = addedAt
        self.isUserAdded = isUserAdded
        self.keepsFinishedItems = keepsFinishedItems
    }
}

extension PeerEntry {
    /// The user added the device by its address; in a file from a build before `isUserAdded`,
    /// `isManual` stands in (the app fixes it once at launch, `settleAtLaunch`).
    var isAddedByUser: Bool { isUserAdded ?? isManual }

    /// Never online with our group code, last seen with another one, and not added by the user:
    /// a device someone else's, which the sheet's list does not keep. One that was online with us
    /// once and later shows another code is kept: that is the laptop whose code changed.
    public var isStranger: Bool {
        lastState == .wrongGroupCode && lastOnlineAt == nil && !isAddedByUser
    }

    /// Online with us once, added by the user, or used: a device the sheet's list keeps. One
    /// seen only connecting, unreachable or offline is not (it may be anyone's, and the sheet
    /// could send it nothing by itself); it is kept once it comes online with us.
    public var isWorthKeeping: Bool {
        lastOnlineAt != nil || isAddedByUser || lastUsedAt != nil
    }

    /// The latest of when it was last online, last used and first saved; nil when none is known.
    public var lastActivity: Date? {
        [lastOnlineAt, lastUsedAt, addedAt].compactMap { $0 }.max()
    }

    /// Not online and not used for longer than `PeerDirectory.expiry`. An entry without any date
    /// never expires: the app stamps `addedAt` on such entries when it reads them.
    public func isExpired(at now: Date) -> Bool {
        guard let last = lastActivity else { return false }
        return now.timeIntervalSince(last) > PeerDirectory.expiry
    }
}

extension PeerEntry {
    /// Host names that say nothing about the machine. Keep in step with
    /// `DeviceNames.placeholderHosts` in WarpCore, which this package does not link.
    static let placeholderHosts: Set<String> = ["", "ios-device", "apple-device", "localhost"]

    /// The host name to show: the one the app rendered, else (in an older file) the stored host
    /// name unless it is a placeholder such as "iOS-device".
    public var shownHost: String? {
        if let host { return host.isEmpty ? nil : host }
        let raw = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.placeholderHosts.contains(raw.lowercased()) ? nil : raw
    }
}

extension PeerEntry {
    /// How one snapshot of the device shows it, rendered by the app with WarpCore's rules.
    public struct Look: Sendable, Equatable {
        public var title: String
        /// The host name to show; nil when there is none.
        public var host: String?
        /// The device type's label ("Linux"); nil when not known.
        public var kind: String?
        public var symbol: String
        /// Whether the snapshot carries what DNS-SD said. A device known only by its address has
        /// no SRV target and states no kind.
        public var fromDiscovery: Bool

        public init(title: String, host: String?, kind: String?, symbol: String, fromDiscovery: Bool) {
            self.title = title
            self.host = host
            self.kind = kind
            self.symbol = symbol
            self.fromDiscovery = fromDiscovery
        }
    }

    /// Takes the title, host, kind and symbol from a snapshot of the device. The app then draws
    /// `machine` from what is stored.
    ///
    /// The title is taken while the device is online, since the device's own name comes with
    /// its machine info. Before that a snapshot gives only the host name, which must not replace
    /// a name learnt earlier. A device never seen online has no such name to lose, so its title
    /// follows every snapshot. An older build titled such a device by its raw host name
    /// ("DESKTOP-RSEBF7F", "iOS-device"), and the device may never come online to fix it.
    ///
    /// A snapshot of a device known only by its address does not blank what discovery found
    /// before. Without an SRV target or a stated kind it would turn the host "Andrews-iPad" into
    /// none and the iPad symbol into the generic one. It still sets what it does know: a host
    /// name that is not a placeholder, a type guessed from that name. While it keeps what
    /// discovery found, it keeps the title too ("iOS-device" would replace "Andrews-iPad").
    public mutating func take(_ look: Look, isOnline: Bool) {
        // `host` is nil only in an entry the app has not drawn yet: a new one, or one from a file
        // written before device types.
        let keepsFound = !look.fromDiscovery && host != nil
        if isOnline || (lastOnlineAt == nil && !keepsFound) { title = look.title }
        if keepsFound {
            if let shown = look.host { host = shown }
            if let label = look.kind {
                kind = label
                symbol = look.symbol
            }
        } else {
            host = look.host ?? ""
            kind = look.kind ?? ""
            symbol = look.symbol
        }
    }
}

/// Where the sheet can send a message by itself: the device's last known address and ports, and
/// the host name its certificate must carry.
public struct DirectRoute: Sendable, Equatable {
    public var address: String
    public var port: UInt16
    public var authPort: UInt16
    public var hostname: String

    public init(address: String, port: UInt16, authPort: UInt16, hostname: String) {
        self.address = address
        self.port = port
        self.authPort = authPort
        self.hostname = hostname
    }
}

/// Where the sheet can send files by itself: the same as a `DirectRoute`, which the sheet's
/// RegisterService and certificate probe use alike.
public typealias FileRoute = DirectRoute

extension PeerEntry {
    /// Set only for a device the app has seen online, with the same group code, that takes
    /// messages and has a registration port (api v2). The host name is required too: it is how
    /// the sheet tells that an address still belongs to this device.
    public var directRoute: DirectRoute? {
        guard acceptsText else { return nil }
        return fileRoute
    }

    /// `directRoute` without `acceptsText`: files need no messages. So api v1, a wrong group
    /// code and devices never seen online are out.
    public var fileRoute: FileRoute? {
        guard lastState != .wrongGroupCode, lastOnlineAt != nil, apiVersion == "2",
              let address, !address.isEmpty, let port, port != 0, let authPort, authPort != 0,
              !hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return FileRoute(address: address, port: port, authPort: authPort, hostname: hostname)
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

    /// How long an entry stays without the device being online or used (`PeerEntry.isExpired`).
    public static let expiry: TimeInterval = 30 * 24 * 60 * 60

    /// The saved devices in display order, without strangers, devices never online, added or
    /// used, and expired entries (`kept`). A
    /// missing, corrupt or newer file reads as no devices: the sheet then offers "Choose in Warp
    /// Transfer", and the app rewrites the file soon.
    ///
    /// Only the app writes the file, so what the sheet sends by itself reaches `lastUsedAt` only
    /// once the app runs. Both pass `pendingUses(outbox:)`: without it, a device the sheet sends
    /// to every day while the app does not run would expire 30 days after the app last saw it.
    public func load(now: Date = .now, pendingUses: [String: Date] = [:]) -> [PeerEntry] {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONFile.decoder().decode(File.self, from: data),
              file.v == Self.schemaVersion
        else { return [] }
        return Self.kept(file.peers, now: now, pendingUses: pendingUses)
    }

    /// Writes what `kept` keeps of `peers` atomically.
    public func save(_ peers: [PeerEntry], now: Date = .now) throws {
        let file = File(v: Self.schemaVersion, peers: Self.kept(peers, now: now))
        try JSONFile.encoder().encode(file).write(to: url, options: .atomic)
    }

    /// `peers` without strangers (`PeerEntry.isStranger`), entries not worth keeping
    /// (`PeerEntry.isWorthKeeping`) and entries expired at `now`, in display order, one entry per
    /// id, at most `maxEntries`. The filter comes first, so that strangers cannot take the places
    /// of devices that are kept.
    ///
    /// `pendingUses` (`pendingUses(outbox:)`) first moves each listed device's `lastUsedAt` up to
    /// its date, so that a use the app has not taken in yet counts in the order and in expiry. It
    /// never adds a device.
    public static func kept(_ peers: [PeerEntry], now: Date, pendingUses: [String: Date] = [:]) -> [PeerEntry] {
        let used = pendingUses.isEmpty ? peers : peers.map { entry in
            var entry = entry
            if let date = pendingUses[entry.id], (entry.lastUsedAt ?? .distantPast) < date { entry.lastUsedAt = date }
            return entry
        }
        return arranged(used.filter { !$0.isStranger && $0.isWorthKeeping && !$0.isExpired(at: now) })
    }

    /// When the share sheet last used each device in ways the app has not taken in yet, by peer
    /// id: the shares it sent by itself (`SentNotesJournal`, `SentFilesJournal`) and those it
    /// queued for the app (ready/ and sending/, not finished or declined). The app moves these
    /// into `lastUsedAt` as it imports and lists them (`OutboxCoordinator.peerUsed`,
    /// `noteTargetsUsed`); until then `load` and `kept` count them. Unreadable records are left out.
    public static func pendingUses(outbox: Outbox) -> [String: Date] {
        var uses: [(String, Date)] = []
        if let notes = try? SentNotesJournal(root: outbox.root) {
            uses += notes.pending().notes.map { ($0.peer, $0.sentAt) }
        }
        if let files = try? SentFilesJournal(root: outbox.root) {
            uses += files.pending().records.map { ($0.peer, $0.sentAt) }
        }
        for queue in [Outbox.Queue.ready, .sending] {
            for job in outbox.jobs(in: queue).jobs where !job.lastKnownState.isFinal {
                if let peer = job.target?.peer { uses.append((peer, job.createdAt)) }
            }
        }
        return Dictionary(uses, uniquingKeysWith: max)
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
