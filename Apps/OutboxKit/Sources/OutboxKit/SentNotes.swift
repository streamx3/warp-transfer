// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// A message the sheet delivered by itself. The app adds it to that device's conversation.
public struct SentNote: Sendable, Equatable, Identifiable {
    static let schemaVersion = 1

    /// The share's job id, so one share is one note however often it is read.
    public var id: UUID
    /// The receiver's ConnectID string.
    public var peer: String
    public var text: String
    /// Stored to the second; `init` rounds it down to match.
    public var sentAt: Date

    public init(id: UUID, peer: String, text: String, sentAt: Date) {
        self.id = id
        self.peer = peer
        self.text = text
        self.sentAt = Date(timeIntervalSince1970: sentAt.timeIntervalSince1970.rounded(.down))
    }

    func encoded() throws -> Data {
        try JSONFile.encoder().encode(self)
    }
}

extension SentNote: Codable {
    private enum CodingKeys: String, CodingKey { case v, id, peer, text, sentAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .v)
        guard version == Self.schemaVersion else { throw OutboxError.unsupportedSchema(version) }
        id = try c.decode(UUID.self, forKey: .id)
        peer = try c.decode(String.self, forKey: .peer)
        text = try c.decode(String.self, forKey: .text)
        sentAt = try c.decode(Date.self, forKey: .sentAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .v)
        try c.encode(id, forKey: .id)
        try c.encode(peer, forKey: .peer)
        try c.encode(text, forKey: .text)
        try c.encode(sentAt, forKey: .sentAt)
    }
}

/// `SentNotes/<id>.json`: one file per message the sheet delivered. The extension writes each
/// file once; the app reads it, adds the note, then deletes it.
///
/// A file appears whole or not at all (written as `.<id>.tmp`, then one `renamex_np(RENAME_EXCL)`),
/// and is never overwritten, so a note cannot be lost to a half-written file or counted twice
/// under one id. The app deletes a file only after it has the note, so a crash in between shows
/// it again rather than losing it; the app skips ids it already has.
public struct SentNotesJournal: Sendable {
    public static let folderName = "SentNotes"
    /// More than this waiting means the app has not run for a long time; the sheet stops adding.
    public static let maxPending = 256

    private let journal: Journal<SentNote>

    public var directory: URL { journal.directory }

    /// Creates the folder if needed, excluded from backup.
    public init(root: URL) throws {
        journal = try Journal(root: root, folderName: Self.folderName, maxPending: Self.maxPending)
    }

    func fileURL(_ id: UUID) -> URL {
        journal.fileURL(id)
    }

    /// Extension only. Returns false, writing nothing, when `maxPending` notes are already
    /// waiting. Throws `alreadyExists` for an id already recorded, which is left as it was.
    @discardableResult
    public func record(_ note: SentNote) throws -> Bool {
        try journal.record(note)
    }

    /// The app, and the sheet for `PeerDirectory.pendingUses`. The notes waiting, oldest first, and
    /// the names of files that could not be read.
    public func pending() -> (notes: [SentNote], unreadable: [String]) {
        let pending = journal.pending()
        return (pending.records, pending.unreadable)
    }

    /// App only. A note that is not there is fine.
    public func remove(_ id: UUID) throws {
        try journal.remove(id)
    }

    /// App only, at launch: removes temporary files and unreadable notes older than an hour.
    /// Returns how many it removed.
    @discardableResult
    public func sweep(now: Date = .now) -> Int {
        journal.sweep(now: now)
    }
}

extension SentNote: JournalRecord {}

/// What a journal keeps: one record per share, named by the share's job id.
protocol JournalRecord: Codable, Sendable {
    var id: UUID { get }
    var sentAt: Date { get }
}

/// The files behind `SentNotesJournal` and `SentFilesJournal`: `<folder>/<id>.json`, one per
/// record, written once by the sheet and read, then deleted, by the app.
struct Journal<Record: JournalRecord>: Sendable {
    /// Leftovers older than this are removed by `sweep`.
    static var staleAge: TimeInterval { 60 * 60 }

    let directory: URL
    let maxPending: Int

    /// Creates the folder if needed, excluded from backup.
    init(root: URL, folderName: String, maxPending: Int) throws {
        directory = root.appending(path: folderName, directoryHint: .isDirectory)
        self.maxPending = maxPending
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = directory
        try folder.setResourceValues(values)
    }

    func fileURL(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).json", directoryHint: .notDirectory)
    }

    private func temporaryURL(_ id: UUID) -> URL {
        directory.appending(path: ".\(id.uuidString).tmp", directoryHint: .notDirectory)
    }

    /// False, writing nothing, when `maxPending` records are already waiting. Throws
    /// `alreadyExists` for an id already recorded, which is left as it was.
    func record(_ record: Record) throws -> Bool {
        guard pendingNames().count < maxPending else { return false }
        let temporary = temporaryURL(record.id)
        try JSONFile.encoder().encode(record).write(to: temporary)
        do {
            guard try renameExclusive(temporary, to: fileURL(record.id)) else { throw OutboxError.notFound(record.id) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return true
    }

    /// The records waiting, oldest first, and the names of files that could not be read.
    func pending() -> (records: [Record], unreadable: [String]) {
        var records: [Record] = []
        var unreadable: [String] = []
        for name in pendingNames() {
            let stem = String(name.dropLast(".json".count))
            guard let id = UUID(uuidString: stem), id.uuidString == stem,
                  let data = try? Data(contentsOf: directory.appending(path: name, directoryHint: .notDirectory)),
                  let record = try? JSONFile.decoder().decode(Record.self, from: data), record.id == id
            else {
                unreadable.append(name)
                continue
            }
            records.append(record)
        }
        records.sort { ($0.sentAt, $0.id.uuidString) < ($1.sentAt, $1.id.uuidString) }
        return (records, unreadable)
    }

    /// Whether a record for `id` is there, read or not.
    func contains(_ id: UUID) -> Bool {
        var info = stat()
        return lstat(fileURL(id).path, &info) == 0
    }

    /// A record that is not there is fine.
    func remove(_ id: UUID) throws {
        let path = fileURL(id).path
        if unlink(path) == 0 { return }
        let code = errno
        guard code != ENOENT else { return }
        throw OutboxError.posix(operation: "unlink", path: path, code: code)
    }

    /// Removes temporary files and unreadable records older than `staleAge`. Returns how many.
    func sweep(now: Date) -> Int {
        let unreadable = Set(pending().unreadable)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed = 0
        for name in names where (name.hasPrefix(".") && name.hasSuffix(".tmp")) || unreadable.contains(name) {
            let url = directory.appending(path: name, directoryHint: .notDirectory)
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > Self.staleAge else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    /// `<id>.json` files: dot files are the sheet's work in progress.
    private func pendingNames() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && $0.hasSuffix(".json") }.sorted()
    }
}
