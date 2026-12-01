// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct SentNotesTests {
    func note(_ id: UUID = UUID(), text: String = "https://example.org", at date: Date = t0) -> SentNote {
        SentNote(id: id, peer: "THINKBOOK-1", text: text, sentAt: date)
    }

    @Test func recordThenPending() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        let one = note()
        #expect(try journal.record(one))
        let pending = journal.pending()
        #expect(pending.notes == [one])
        #expect(pending.unreadable.isEmpty)
        #expect(entries(journal.directory) == ["\(one.id.uuidString).json"])
        #expect(try temp.url.appending(path: SentNotesJournal.folderName).resourceValues(forKeys: [.isExcludedFromBackupKey])
            .isExcludedFromBackup == true)
    }

    @Test func sentAtIsKeptToTheSecond() {
        let precise = Date(timeIntervalSince1970: 1_800_000_000.75)
        #expect(note(at: precise).sentAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    /// One share is one note: a second record under its id fails and leaves the first.
    @Test func neverOverwrites() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        let id = UUID()
        try journal.record(note(id, text: "first"))
        #expect(throws: OutboxError.alreadyExists(journal.fileURL(id).path)) {
            try journal.record(note(id, text: "second"))
        }
        #expect(journal.pending().notes.map(\.text) == ["first"])
        #expect(entries(journal.directory) == ["\(id.uuidString).json"])   // no temporary file left
    }

    @Test func atMostMaxPending() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        for i in 0..<SentNotesJournal.maxPending {
            #expect(try journal.record(note(at: t0 + Double(i))))
        }
        #expect(try journal.record(note()) == false)
        #expect(journal.pending().notes.count == SentNotesJournal.maxPending)
        // Room again once the app took one.
        try journal.remove(journal.pending().notes[0].id)
        #expect(try journal.record(note()))
    }

    @Test func dotFilesAndOthersAreNotNotes() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        try temp.write("\(SentNotesJournal.folderName)/.\(UUID().uuidString).tmp", "half")
        try temp.write("\(SentNotesJournal.folderName)/.hidden.json", "{}")
        try temp.write("\(SentNotesJournal.folderName)/notes.txt", "x")
        #expect(journal.pending().notes.isEmpty)
        #expect(journal.pending().unreadable.isEmpty)
    }

    @Test func corruptFilesAreReportedNotFatal() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        let good = note()
        try journal.record(good)
        let corrupt = "\(UUID().uuidString).json"
        try temp.write("\(SentNotesJournal.folderName)/\(corrupt)", "{\"v\":1,")
        // A file whose name is not its note's id.
        let misnamed = "\(UUID().uuidString).json"
        try temp.write("\(SentNotesJournal.folderName)/\(misnamed)", String(decoding: try note().encoded(), as: UTF8.self))
        let newer = "\(UUID().uuidString).json"
        try temp.write("\(SentNotesJournal.folderName)/\(newer)", #"{"v":2}"#)
        let pending = journal.pending()
        #expect(pending.notes == [good])
        #expect(Set(pending.unreadable) == [corrupt, misnamed, newer])
    }

    @Test func removeIsIdempotent() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        let one = note()
        try journal.record(one)
        try journal.remove(one.id)
        try journal.remove(one.id)
        #expect(journal.pending().notes.isEmpty)
    }

    @Test func oldestFirstThenByID() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        let late = note(text: "late", at: t0 + 10)
        let a = note(UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, text: "a", at: t0)
        let b = note(UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!, text: "b", at: t0)
        for n in [late, b, a] { try journal.record(n) }
        #expect(journal.pending().notes.map(\.text) == ["a", "b", "late"])
    }

    @Test func sweepRemovesOnlyStaleLeftovers() throws {
        let temp = try TempDir()
        let journal = try SentNotesJournal(root: temp.url)
        let good = note()
        try journal.record(good)
        let folder = SentNotesJournal.folderName
        let staleTemp = ".\(UUID().uuidString).tmp", freshTemp = ".\(UUID().uuidString).tmp"
        let staleCorrupt = "\(UUID().uuidString).json", freshCorrupt = "\(UUID().uuidString).json"
        for name in [staleTemp, freshTemp, staleCorrupt, freshCorrupt] { try temp.write("\(folder)/\(name)", "x") }
        let old = Date.now - 2 * 60 * 60
        for name in [staleTemp, staleCorrupt] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: temp.path("\(folder)/\(name)").path)
        }
        // A readable note is the app's to import, however old.
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: journal.fileURL(good.id).path)

        #expect(journal.sweep() == 2)
        #expect(Set(entries(journal.directory)) == [freshTemp, freshCorrupt, "\(good.id.uuidString).json"])
        #expect(journal.pending().notes == [good])
    }
}
