// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// One share, as stored in `job.json` (schema 1).
///
/// The job's place in the outbox (staging, ready or sending) is its state as far as the two
/// processes are concerned. These fields only record what the app learned about it.
///
/// Dates are stored to the second, in ISO 8601. `init` rounds `createdAt` down to match, so a job
/// compares equal to itself after a round trip.
public struct OutboxJob: Sendable, Equatable, Identifiable {
    public static let schemaVersion = 1

    public struct File: Codable, Sendable, Equatable {
        /// The item's name in the job's items/ folder, also its top-level name in the offer.
        public var name: String
        /// For a folder, the total of the files inside it.
        public var bytes: UInt64
        public var uti: String?

        public init(name: String, bytes: UInt64, uti: String? = nil) {
            self.name = name
            self.bytes = bytes
            self.uti = uti
        }
    }

    /// `{ "files": [...] }` or `{ "text": "..." }`.
    public enum Payload: Sendable, Equatable {
        case files([File])
        case text(String)
    }

    /// The device chosen in the sheet. nil means "choose in the app".
    public struct Target: Codable, Sendable, Equatable {
        /// The peer's ConnectID string.
        public var peer: String
        public var title: String
        public var address: String?

        public init(peer: String, title: String, address: String? = nil) {
            self.peer = peer
            self.title = title
            self.address = address
        }
    }

    /// The op key the job was last offered under. Keys are uptime microseconds, so a key means
    /// something only within the boot it was made in.
    public struct Offer: Codable, Sendable, Equatable {
        public var key: UInt64
        public var boot: String

        public init(key: UInt64, boot: String) {
            self.key = key
            self.boot = boot
        }
    }

    public enum State: String, Codable, Sendable, CaseIterable {
        case new, waiting, transferring, failed, stopped, declined, finished

        /// Finished or declined: the job is never sent again and is no longer waiting.
        public var isFinal: Bool { self == .finished || self == .declined }
    }

    public var id: UUID
    public var createdAt: Date
    public var target: Target?
    public var payload: Payload
    /// Whether the offer asks for zlib. Media-only jobs are offered without it.
    public var compress: Bool
    public var offer: Offer?
    public var lastKnownState: State
    public var autoAttempts: Int
    public var lastError: String?
    /// Set once the receiver started pulling, and never cleared: upstream resets any row whose
    /// key matches back to waiting, so a key that may have finished must not be offered again.
    /// (A text has no pull; `ReofferPolicy` treats a failed text as possibly delivered.)
    public var reachedTransfer: Bool

    public init(id: UUID = UUID(), createdAt: Date = .now, target: Target? = nil, payload: Payload,
                compress: Bool, offer: Offer? = nil, lastKnownState: State = .new, autoAttempts: Int = 0,
                lastError: String? = nil, reachedTransfer: Bool = false) {
        self.id = id
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.target = target
        self.payload = payload
        self.compress = compress
        self.offer = offer
        self.lastKnownState = lastKnownState
        self.autoAttempts = autoAttempts
        self.lastError = lastError
        self.reachedTransfer = reachedTransfer
    }

    /// Bytes waiting to go: the files' sizes, or the text's UTF-8 length. Sizes that do not fit
    /// in 64 bits give `UInt64.max`; `commit` refuses such a job, but a job.json read back must
    /// never crash the reader.
    public var totalBytes: UInt64 {
        switch payload {
        case .files(let files):
            files.reduce(UInt64(0)) { total, file in
                let (sum, overflow) = total.addingReportingOverflow(file.bytes)
                return overflow ? .max : sum
            }
        case .text(let text):
            UInt64(text.utf8.count)
        }
    }

    /// Sorted keys, so the same job always writes the same bytes.
    public func encoded() throws -> Data {
        try JSONFile.encoder().encode(self)
    }

    /// Throws `OutboxError.unsupportedSchema` for any "v" other than 1: a job written by a newer
    /// build must never be misread as this schema.
    public static func decoded(from data: Data) throws -> OutboxJob {
        try JSONFile.decoder().decode(OutboxJob.self, from: data)
    }
}

extension OutboxJob: Codable {
    private enum CodingKeys: String, CodingKey {
        case v, id, createdAt, target, payload, compress, offer, lastKnownState, autoAttempts, lastError,
             reachedTransfer
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .v)
        guard version == Self.schemaVersion else { throw OutboxError.unsupportedSchema(version) }
        id = try c.decode(UUID.self, forKey: .id)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        target = try c.decodeIfPresent(Target.self, forKey: .target)
        payload = try c.decode(Payload.self, forKey: .payload)
        compress = try c.decode(Bool.self, forKey: .compress)
        offer = try c.decodeIfPresent(Offer.self, forKey: .offer)
        lastKnownState = try c.decode(State.self, forKey: .lastKnownState)
        autoAttempts = try c.decode(Int.self, forKey: .autoAttempts)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        reachedTransfer = try c.decodeIfPresent(Bool.self, forKey: .reachedTransfer) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .v)
        try c.encode(id, forKey: .id)
        try c.encode(createdAt, forKey: .createdAt)
        // Optionals are written as null rather than left out, so every job.json shows every field.
        try c.encode(target, forKey: .target)
        try c.encode(payload, forKey: .payload)
        try c.encode(compress, forKey: .compress)
        try c.encode(offer, forKey: .offer)
        try c.encode(lastKnownState, forKey: .lastKnownState)
        try c.encode(autoAttempts, forKey: .autoAttempts)
        try c.encode(lastError, forKey: .lastError)
        try c.encode(reachedTransfer, forKey: .reachedTransfer)
    }
}

extension OutboxJob.Payload: Codable {
    private enum CodingKeys: String, CodingKey { case files, text }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch (c.contains(.files), c.contains(.text)) {
        case (true, false): self = .files(try c.decode([OutboxJob.File].self, forKey: .files))
        case (false, true): self = .text(try c.decode(String.self, forKey: .text))
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                                                    debugDescription: "payload needs exactly one of files or text"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .files(let files): try c.encode(files, forKey: .files)
        case .text(let text): try c.encode(text, forKey: .text)
        }
    }
}

/// The boot this process runs in (`kern.bootsessionuuid`), or nil if it cannot be read.
///
/// Op keys are uptime microseconds, so a stored key may be reused only in the boot it came from.
/// nil never matches a stored boot, which means "offer under a new key".
public func currentBootID() -> String? {
    var size = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
    let id = String(decoding: buffer.prefix(size).prefix { $0 != 0 }, as: UTF8.self)
    return id.isEmpty ? nil : id
}

/// The JSON settings shared by every file in the group container.
enum JSONFile {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
