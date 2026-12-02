// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct SentFilesTests {
    func record(_ id: UUID = UUID(), at date: Date = t0, items: Int = 2) -> SentFilesRecord {
        SentFilesRecord(id: id, peer: "THINKBOOK-1", items: items, bytes: 1234, sentAt: date)
    }

    @Test func roundTrip() throws {
        let temp = try TempDir()
        let journal = try SentFilesJournal(root: temp.url)
        let one = record()
        #expect(!journal.contains(one.id))
        #expect(try journal.record(one))
        #expect(journal.contains(one.id))
        #expect(journal.pending().records == [one])
        #expect(journal.pending().unreadable.isEmpty)
        #expect(entries(journal.directory) == ["\(one.id.uuidString).json"])
        #expect(try temp.url.appending(path: SentFilesJournal.folderName)
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let json = try String(contentsOf: journal.fileURL(one.id), encoding: .utf8)
        #expect(json.contains(#""v":1"#) && json.contains(#""items":2"#) && json.contains(#""bytes":1234"#))
    }

    @Test func fromADeliveredJob() throws {
        let job = OutboxJob(createdAt: t0, target: .init(peer: "THINKBOOK-1", title: "thinkbook"),
                            payload: .files([.init(name: "a", bytes: 10), .init(name: "b", bytes: 5)]), compress: false)
        let made = try #require(SentFilesRecord(job: job, sentAt: t0 + 0.5))
        #expect(made == SentFilesRecord(id: job.id, peer: "THINKBOOK-1", items: 2, bytes: 15, sentAt: t0))
        #expect(SentFilesRecord(job: OutboxJob(payload: .files([]), compress: false), sentAt: t0) == nil)  // no target
        #expect(SentFilesRecord(job: OutboxJob(target: .init(peer: "x", title: "x"), payload: .text("x"), compress: false),
                                sentAt: t0) == nil)
    }

    /// One share is one record: a second under its id fails and leaves the first.
    @Test func neverOverwrites() throws {
        let temp = try TempDir()
        let journal = try SentFilesJournal(root: temp.url)
        let id = UUID()
        try journal.record(record(id, items: 1))
        #expect(throws: OutboxError.alreadyExists(journal.fileURL(id).path)) { try journal.record(record(id, items: 9)) }
        #expect(journal.pending().records.map(\.items) == [1])
        #expect(entries(journal.directory) == ["\(id.uuidString).json"])
    }

    @Test func atMostMaxPending() throws {
        let temp = try TempDir()
        let journal = try SentFilesJournal(root: temp.url)
        for i in 0..<SentFilesJournal.maxPending {
            #expect(try journal.record(record(at: t0 + Double(i))))
        }
        #expect(try journal.record(record()) == false)
        try journal.remove(journal.pending().records[0].id)
        #expect(try journal.record(record()))
    }

    @Test func removeIsIdempotentAndCorruptFilesAreReported() throws {
        let temp = try TempDir()
        let journal = try SentFilesJournal(root: temp.url)
        let good = record()
        try journal.record(good)
        let corrupt = "\(UUID().uuidString).json"
        try temp.write("\(SentFilesJournal.folderName)/\(corrupt)", #"{"v":2}"#)
        #expect(journal.pending().records == [good])
        #expect(journal.pending().unreadable == [corrupt])
        try journal.remove(good.id)
        try journal.remove(good.id)
        #expect(!journal.contains(good.id))
        let old = Date.now - 2 * 60 * 60
        try FileManager.default.setAttributes([.modificationDate: old],
                                              ofItemAtPath: temp.path("\(SentFilesJournal.folderName)/\(corrupt)").path)
        #expect(journal.sweep() == 1)
        #expect(entries(journal.directory).isEmpty)
    }

    /// Notes and files keep their own folders.
    @Test func separateFromNotes() throws {
        let temp = try TempDir()
        let files = try SentFilesJournal(root: temp.url)
        let notes = try SentNotesJournal(root: temp.url)
        let id = UUID()
        try files.record(record(id))
        try notes.record(SentNote(id: id, peer: "THINKBOOK-1", text: "x", sentAt: t0))
        #expect(files.pending().records.map(\.id) == [id])
        #expect(notes.pending().notes.map(\.id) == [id])
        #expect(files.pending().unreadable.isEmpty && notes.pending().unreadable.isEmpty)
    }
}
