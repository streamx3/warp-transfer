// SPDX-License-Identifier: MPL-2.0

import Foundation

/// A share of files the sheet delivered by itself, with the receiver's confirmation. The app marks
/// the device used, and removes a job it took over under the same id: the sheet finished after
/// all.
public struct SentFilesRecord: Sendable, Equatable, Identifiable {
    static let schemaVersion = 1

    /// The share's job id.
    public var id: UUID
    /// The receiver's ConnectID string.
    public var peer: String
    /// How many top-level items, and their total size.
    public var items: Int
    public var bytes: UInt64
    /// Stored to the second; `init` rounds it down to match.
    public var sentAt: Date

    public init(id: UUID, peer: String, items: Int, bytes: UInt64, sentAt: Date) {
        self.id = id
        self.peer = peer
        self.items = items
        self.bytes = bytes
        self.sentAt = Date(timeIntervalSince1970: sentAt.timeIntervalSince1970.rounded(.down))
    }

    /// The record for a delivered job: its id, target and files.
    public init?(job: OutboxJob, sentAt: Date) {
        guard let target = job.target, case .files(let files) = job.payload else { return nil }
        self.init(id: job.id, peer: target.peer, items: files.count, bytes: job.totalBytes, sentAt: sentAt)
    }
}

extension SentFilesRecord: Codable, JournalRecord {
    private enum CodingKeys: String, CodingKey { case v, id, peer, items, bytes, sentAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .v)
        guard version == Self.schemaVersion else { throw OutboxError.unsupportedSchema(version) }
        id = try c.decode(UUID.self, forKey: .id)
        peer = try c.decode(String.self, forKey: .peer)
        items = try c.decode(Int.self, forKey: .items)
        bytes = try c.decode(UInt64.self, forKey: .bytes)
        sentAt = try c.decode(Date.self, forKey: .sentAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .v)
        try c.encode(id, forKey: .id)
        try c.encode(peer, forKey: .peer)
        try c.encode(items, forKey: .items)
        try c.encode(bytes, forKey: .bytes)
        try c.encode(sentAt, forKey: .sentAt)
    }
}

/// What the app does with a `SentFilesRecord` (18.10 step 2, P3). Pure.
///
/// A share the sheet delivered only marks its device used (decision 9). The record also settles
/// a job the app took over before the sheet could remove it, under the same id: that job was
/// delivered after all, so it goes, and the record after it.
public enum SentFilesImport {
    public enum Action: Sendable, Equatable {
        /// Leave the record for a later import.
        case keep
        /// Remove the job from this folder, then the record.
        case removeJob(Outbox.Folder)
        /// Remove the record: no job is left.
        case removeRecord
    }

    /// - Parameters:
    ///   - place: where the job with the record's id is (`Outbox.place(of:)`).
    ///   - inUse: the app is offering that job again, or about to act on it. Its record waits for
    ///     the offer to end, rather than pull the folder from under the transfer.
    public static func action(jobAt place: Outbox.JobPlace?, inUse: Bool) -> Action {
        switch place {
        case nil:
            .removeRecord
        // The sheet's own, or in the app's sweep, which removes a job that has a record (`isSent`).
        // The record stays until then: without it, the sweep would hand the job to the app.
        case .sheet?, .takeover?:
            .keep
        case .ready?:
            inUse ? .keep : .removeJob(.ready)
        case .sending?:
            inUse ? .keep : .removeJob(.sending)
        }
    }
}

/// `SentFiles/<id>.json`: one file per share of files the sheet delivered. Built exactly like
/// `SentNotesJournal`: written whole by one RENAME_EXCL, never overwritten, at most `maxPending`
/// waiting; the app reads a record, acts on it, then deletes it.
///
/// It also settles takeovers: a record means delivered, whatever job.json says.
public struct SentFilesJournal: Sendable {
    public static let folderName = "SentFiles"
    /// More than this waiting means the app has not run for a long time; the sheet stops adding.
    public static let maxPending = 256

    private let journal: Journal<SentFilesRecord>

    public var directory: URL { journal.directory }

    /// Creates the folder if needed, excluded from backup.
    public init(root: URL) throws {
        journal = try Journal(root: root, folderName: Self.folderName, maxPending: Self.maxPending)
    }

    func fileURL(_ id: UUID) -> URL {
        journal.fileURL(id)
    }

    /// Sheet only. Returns false, writing nothing, when `maxPending` records are already waiting.
    /// Throws `alreadyExists` for an id already recorded, which is left as it was.
    @discardableResult
    public func record(_ record: SentFilesRecord) throws -> Bool {
        try journal.record(record)
    }

    /// The app, and the sheet for `PeerDirectory.pendingUses`. The records waiting, oldest first,
    /// and the names of files that could not be read.
    public func pending() -> (records: [SentFilesRecord], unreadable: [String]) {
        journal.pending()
    }

    /// Whether the sheet recorded `id` as delivered (and the app has not yet removed the record).
    public func contains(_ id: UUID) -> Bool {
        journal.contains(id)
    }

    /// App only. A record that is not there is fine.
    public func remove(_ id: UUID) throws {
        try journal.remove(id)
    }

    /// App only, at launch: removes temporary files and unreadable records older than an hour.
    /// Returns how many it removed.
    @discardableResult
    public func sweep(now: Date = .now) -> Int {
        journal.sweep(now: now)
    }
}
