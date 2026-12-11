// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

/// What the app keeps of the devices it sees (`PeerBook`), driven as `OutboxCoordinator` drives
/// it: every snapshot updates an entry (`record`), and a debounced save writes what
/// `PeerDirectory.kept` keeps and keeps only that in memory (`save`).
@Suite struct PeerBookTests {
    /// One snapshot of `id`, as `OutboxCoordinator.record` takes it.
    @discardableResult
    static func record(_ book: inout PeerBook, _ id: String, _ state: PeerEntry.LastState, manual: Bool = false,
                       userAdded: Bool = false, at now: Date = t0) -> Bool {
        var entry = book.entry(for: id, title: id, acceptsText: true, now: now)
        entry.hostname = "\(id).local"
        entry.sighted(state, isManual: manual, isUserAdded: userAdded, at: now)
        return book.store(entry)
    }

    /// The debounced save, as `OutboxCoordinator.saveDirectoryNow` runs it.
    static func save(_ book: inout PeerBook, to directory: PeerDirectory, at now: Date = t0) throws {
        let kept = PeerDirectory.kept(Array(book.entries.values), now: now)
        try directory.save(kept, now: now)
        book.keepOnly(kept)
    }

    static func saved(_ directory: PeerDirectory) throws -> String {
        (try? String(contentsOf: directory.url, encoding: .utf8)) ?? ""
    }

    /// The finding of 2026-12-09: a neighbour's laptop on another group code, not added by the
    /// user. Removed as a stranger on its wrong-group-code snapshot, it came back as a new
    /// device with the next one (it left; a Refresh or a resume dialled it again; it could not
    /// be reached) and was saved for 30 days, which the sheet listed as one of the user's own.
    /// With a save after every snapshot, as a slow certificate fetch or the 1 s debounce allow.
    @Test func aStrangerIsNeverWritten() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        var book = PeerBook()
        Self.record(&book, "friend", .online)
        for state in [PeerEntry.LastState.other, .wrongGroupCode, .other, .other, .other] {
            Self.record(&book, "bob-pc", state)
            try Self.save(&book, to: directory)
            let text = try Self.saved(directory)
            #expect(!text.contains("bob-pc"), "written after \(state)")
            #expect(text.contains("friend"))
        }
        #expect(book["bob-pc"] == nil)
        #expect(directory.load(now: t0).map(\.id) == ["friend"])
    }

    /// The same without a save in between: the stranger is not kept in memory either.
    @Test func aStrangerIsNotKeptBetweenSaves() {
        var book = PeerBook()
        for state in [PeerEntry.LastState.other, .wrongGroupCode, .other, .other, .other] {
            Self.record(&book, "bob-pc", state)
        }
        #expect(book["bob-pc"] == nil)
    }

    /// Who is not a stranger stays so: a stranger that comes online with our code (its user
    /// changed it), or that the user adds by address, is kept from then on.
    @Test(arguments: ["online", "added"])
    func aStrangerCanStillBecomeADevice(how: String) throws {
        var book = PeerBook()
        Self.record(&book, "laptop", .wrongGroupCode)
        Self.record(&book, "laptop", .other)
        #expect(book["laptop"] == nil)
        if how == "online" {
            Self.record(&book, "laptop", .online)
            #expect(book["laptop"]?.lastOnlineAt == t0)
        } else {
            Self.record(&book, "laptop", .other, manual: true, userAdded: true)
            #expect(book["laptop"]?.isUserAdded == true)
        }
        Self.record(&book, "laptop", .wrongGroupCode)
        Self.record(&book, "laptop", .other)
        #expect(book["laptop"] != nil)
        #expect(PeerDirectory.kept(Array(book.entries.values), now: t0).map(\.id) == ["laptop"])
    }

    /// The user's own devices: one online once is kept, also after it leaves, until 30 days after
    /// it was last online; one seen only connecting or unreachable is not written until it has
    /// been online with us, been added by the user, or been used.
    @Test func devicesOnlineOnceAddedOrUsedAreKept() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        var book = PeerBook()
        Self.record(&book, "laptop", .other)
        Self.record(&book, "laptop", .online)
        Self.record(&book, "laptop", .other)
        Self.record(&book, "typed", .other, manual: true, userAdded: true)
        Self.record(&book, "used", .other)
        var used = book.entry(for: "used", title: "used", acceptsText: true, now: t0)
        used.lastUsedAt = t0
        book.store(used)
        Self.record(&book, "passing", .other)
        Self.record(&book, "registered", .other, manual: true)
        try Self.save(&book, to: directory)
        #expect(Set(directory.load(now: t0).map(\.id)) == ["laptop", "typed", "used"])
        #expect(directory.load(now: t0 + 29 * 86_400).map(\.id).contains("laptop"))
        #expect(!directory.load(now: t0 + 31 * 86_400).map(\.id).contains("laptop"))
    }

    /// Whether the device keeps the items of a cut transfer it finished (TXT `keeps-finished`)
    /// is written to peers.json; a file from an older build has no such key and reads as false.
    @Test func keepsFinishedItemsIsSavedAndOldFilesReadFalse() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        var book = PeerBook()
        var entry = book.entry(for: "phone", title: "phone", acceptsText: true, now: t0)
        entry.sighted(.online, isManual: false, isUserAdded: false, at: t0)
        entry.keepsFinishedItems = true
        book.store(entry)
        Self.record(&book, "laptop", .online)
        try Self.save(&book, to: directory)
        #expect(try Self.saved(directory).contains(#""keepsFinishedItems":true"#))
        let loaded = directory.load(now: t0)
        #expect(loaded.first { $0.id == "phone" }?.keepsFinishedItems == true)
        #expect(loaded.first { $0.id == "laptop" }?.keepsFinishedItems != true)

        let json = #"{"v":1,"peers":[{"id":"old","title":"old","hostname":"old","isManual":false,"#
            + #""acceptsText":true,"lastState":"other","lastOnlineAt":"2027-01-14T08:00:00Z","kind":"iPhone"}]}"#
        try Data(json.utf8).write(to: directory.url)
        let old = try #require(directory.load(now: t0).first)
        #expect(old.keepsFinishedItems == nil && old.keepsFinishedItems != true)
    }

    /// The finding of 2026-12-09 on migration: a file from an older build has no `isUserAdded`,
    /// and `isManual` stands in. The first snapshot used to undo that: DNS-SD finds the device
    /// (`isManual` false, and the core says it was added by the user only in the run it was), and
    /// on another group code it was dropped as a stranger. Launch fixes `isUserAdded` once.
    @Test func aDeviceAddedInAnOlderBuildStaysAUserDevice() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let json = #"{"v":1,"peers":[{"id":"thinkbook","title":"thinkbook","hostname":"thinkbook","#
            + #""isManual":true,"acceptsText":true,"lastState":"wrongGroupCode"},"#
            + #"{"id":"found","title":"found","hostname":"found","isManual":false,"#
            + #""acceptsText":true,"lastState":"other","lastOnlineAt":"2027-01-14T08:00:00Z"}]}"#
        try Data(json.utf8).write(to: directory.url)
        var loaded = directory.load(now: t0)
        #expect(Set(loaded.map(\.id)) == ["thinkbook", "found"])
        for i in loaded.indices {
            let changed = loaded[i].settleAtLaunch(now: t0)
            #expect(changed)
        }
        #expect(loaded.first { $0.id == "thinkbook" }?.isUserAdded == true)
        #expect(loaded.first { $0.id == "found" }?.isUserAdded == false)
        var book = PeerBook(loaded)
        try Self.save(&book, to: directory)

        // Found by DNS-SD in this run, still on the other code.
        Self.record(&book, "thinkbook", .other)
        Self.record(&book, "thinkbook", .wrongGroupCode)
        try Self.save(&book, to: directory)
        let saved = try #require(directory.load(now: t0).first { $0.id == "thinkbook" })
        #expect(saved.isUserAdded == true && !saved.isManual && !saved.isStranger)

        // Fixed once: a later launch changes nothing.
        var again = directory.load(now: t0)
        for i in again.indices {
            let changed = again[i].settleAtLaunch(now: t0)
            #expect(!changed)
        }
    }
}
