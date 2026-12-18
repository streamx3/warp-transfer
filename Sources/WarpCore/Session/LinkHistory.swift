// SPDX-License-Identifier: MPL-2.0

import Foundation

/// How fast one finished transfer ran: its bytes over the time from its first piece to its end.
public struct LinkSample: Codable, Sendable, Equatable {
    public enum Direction: String, Codable, Sendable {
        case send, receive
    }

    /// The peer's ConnectID.
    public var peer: String
    /// `NetworkKey` of the network the transfer ran on.
    public var network: String
    public var direction: Direction
    /// File bytes, before any compression.
    public var bytes: UInt64
    public var seconds: Double
    /// It went through zlib: its rate says as much about the files and the CPU as about the link.
    public var compressed: Bool
    public var date: Date

    public init(peer: String, network: String, direction: Direction, bytes: UInt64, seconds: Double,
                compressed: Bool = false, date: Date) {
        self.peer = peer
        self.network = network
        self.direction = direction
        self.bytes = bytes
        self.seconds = seconds
        self.compressed = compressed
        self.date = date
    }

    public var bytesPerSecond: Double { seconds > 0 ? Double(bytes) / seconds : 0 }

    private enum CodingKeys: String, CodingKey {
        case peer, network, direction, bytes, seconds, compressed, date
    }

    /// A line without `compressed` (none were written before it) reads as uncompressed.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peer = try c.decode(String.self, forKey: .peer)
        network = try c.decode(String.self, forKey: .network)
        direction = try c.decode(Direction.self, forKey: .direction)
        bytes = try c.decode(UInt64.self, forKey: .bytes)
        seconds = try c.decode(Double.self, forKey: .seconds)
        compressed = try c.decodeIfPresent(Bool.self, forKey: .compressed) ?? false
        date = try c.decode(Date.self, forKey: .date)
    }
}

/// What past transfers say about a link, per device, network and direction (owner, 2026-12-18; the
/// passive half of vault §18.14). Every transfer whose own transfer time is at least
/// `minimumDuration` adds a sample; an estimate comes only from samples of the same device,
/// network and direction, so there may be none: nothing is measured before a share.
///
/// A JSON Lines file. Each process appends a sample as one line in one write (`O_APPEND`), so the
/// iOS app and its share sheet can both add to the same file; a line that does not parse is
/// skipped. `compact` drops old lines (the app, at launch).
public struct LinkHistory: Sendable {
    public let url: URL

    /// The file's name, in the directory the app chooses (the App Group's on iOS).
    public static let fileName = "links.jsonl"
    /// Shorter transfers say little about the link: connection set-up and the last acknowledgements
    /// weigh too much.
    public static let minimumDuration: TimeInterval = 1
    /// Older samples are not used, and `compact` removes them.
    public static let maxAge: TimeInterval = 30 * 24 * 3600
    /// An estimate uses at most this many of the latest matching samples.
    public static let recentSamples = 5
    /// `compact` keeps at most this many lines.
    static let maxLines = 2000

    public init(url: URL) {
        self.url = url
    }

    /// Appends `sample`. Failures are ignored: the history only improves estimates.
    public func record(_ sample: LinkSample) {
        guard sample.seconds >= Self.minimumDuration, sample.bytes > 0,
              var line = try? Self.encoder.encode(sample) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// Every sample in the file, oldest first.
    public func samples() -> [LinkSample] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return Self.parse(data)
    }

    /// Bytes per second over the latest `recentSamples` samples of this device, network and
    /// direction within `maxAge`: their bytes over their seconds, so a long transfer weighs more
    /// than a short one. Nil without any.
    ///
    /// `compressed` is how the transfer to estimate goes. Uncompressed (photos, videos) uses only
    /// uncompressed samples: compressible files can run far faster through zlib than the link
    /// carries. Compressed prefers compressed samples and falls back on uncompressed ones (a device
    /// that never takes zlib has only those).
    public static func bytesPerSecond(in samples: [LinkSample], peer: String, network: String,
                                      direction: LinkSample.Direction, compressed: Bool = false,
                                      now: Date = .now) -> Double? {
        let usable = samples.filter {
            $0.peer == peer && $0.network == network && $0.direction == direction
                && now.timeIntervalSince($0.date) <= maxAge && $0.seconds > 0
        }
        var matching = usable.filter { $0.compressed == compressed }
        if matching.isEmpty, compressed { matching = usable.filter { !$0.compressed } }
        let recent = matching.sorted { $0.date < $1.date }.suffix(recentSamples)
        let seconds = recent.reduce(0) { $0 + $1.seconds }
        guard !recent.isEmpty, seconds > 0 else { return nil }
        return Double(recent.reduce(UInt64(0)) { $0 &+ $1.bytes }) / seconds
    }

    /// How long `bytes` should take at the rate `bytesPerSecond` gives; nil without history.
    public static func estimate(bytes: UInt64, in samples: [LinkSample], peer: String, network: String,
                                direction: LinkSample.Direction, compressed: Bool = false,
                                now: Date = .now) -> TimeInterval? {
        guard let rate = bytesPerSecond(in: samples, peer: peer, network: network, direction: direction,
                                        compressed: compressed, now: now),
              rate > 0 else { return nil }
        return Double(bytes) / rate
    }

    /// Rewrites the file without `peer`'s samples (Forget Device). One process at a time, as
    /// `compact`.
    public func remove(peer: String) {
        guard let data = try? Data(contentsOf: url) else { return }
        let all = Self.parse(data)
        let kept = all.filter { $0.peer != peer }
        guard kept.count < all.count else { return }
        rewrite(kept)
    }

    /// Rewrites the file without samples older than `maxAge`, keeping the latest `maxLines`.
    /// One process at a time: the app, at launch. A line another process appends meanwhile may be
    /// lost, which only costs one sample.
    public func compact(now: Date = .now) {
        guard let data = try? Data(contentsOf: url) else { return }
        let lines = data.split(separator: 0x0A)
        let kept = Self.parse(data).filter { now.timeIntervalSince($0.date) <= Self.maxAge }.suffix(Self.maxLines)
        guard kept.count < lines.count else { return }
        rewrite(Array(kept))
    }

    private func rewrite(_ samples: [LinkSample]) {
        var out = Data()
        for sample in samples {
            guard let line = try? Self.encoder.encode(sample) else { continue }
            out.append(line)
            out.append(0x0A)
        }
        try? out.write(to: url, options: .atomic)
    }

    static func parse(_ data: Data) -> [LinkSample] {
        data.split(separator: 0x0A).compactMap { try? decoder.decode(LinkSample.self, from: Data($0)) }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Which network a peer is reached on, without Location permission: the kind of our interface
/// that holds the peer's subnet, that subnet, and (for IPv4) the unique local IPv6 prefixes on the
/// same interface, which most routers keep stable and which tell apart two networks that use the
/// same private IPv4 subnet. Global IPv6 prefixes are left out: many providers change them daily.
/// Two networks that look the same (192.168.1.0/24, no unique local prefix) share a key.
public enum NetworkKey {
    /// "local 192.168.1.0/24 fd12:3456:789a:1::/64", or nil when no interface of ours holds the
    /// peer's subnet (a routed address, or no address).
    public static func towards(_ peer: IPAddress, among addresses: [LocalAddress]) -> String? {
        guard let match = addresses.first(where: {
            NetworkInterfaces.sameSubnet($0.address, peer, prefix: $0.prefixLength)
        }) else { return nil }
        var parts = [kind(of: match.interface), "\(masked(match.address, match.prefixLength))/\(match.prefixLength)"]
        if match.address.isV4 {
            let ula = addresses.filter {
                $0.interface == match.interface && !$0.address.isV4 && ($0.address.bytes[0] & 0xFE) == 0xFC
            }
            parts += Set(ula.map { "\(masked($0.address, 64))/64" }).sorted()
        }
        return parts.joined(separator: " ")
    }

    /// `towards` from an address string and this device's interfaces now.
    public static func towards(_ address: String?) -> String? {
        guard let address, let peer = IPAddress(address) else { return nil }
        let all = NetworkInterfaces.usableAddresses(scope: [.local, .vpn, .carrier])
        return towards(peer, among: all)
    }

    private static func kind(of interface: String) -> String {
        switch InterfaceClass.of(interface) {
        case .local: "local"
        case .vpn: "vpn"
        case .carrier: "carrier"
        case .never: "other"
        }
    }

    private static func masked(_ address: IPAddress, _ prefix: Int) -> IPAddress {
        var remaining = prefix
        let bytes = address.bytes.map { byte -> UInt8 in
            defer { remaining -= 8 }
            if remaining >= 8 { return byte }
            if remaining <= 0 { return 0 }
            return byte & ~(0xFF >> UInt8(remaining))
        }
        return IPAddress(bytes: bytes) ?? address
    }
}
