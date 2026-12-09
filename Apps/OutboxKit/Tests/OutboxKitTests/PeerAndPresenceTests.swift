// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct PeerDirectoryTests {
    func peer(_ id: String, used: Date? = nil, online: Date? = nil, title: String? = nil,
              userAdded: Bool? = nil) -> PeerEntry {
        PeerEntry(id: id, title: title ?? id, hostname: "\(id).local", lastOnlineAt: online, lastUsedAt: used,
                  isUserAdded: userAdded)
    }

    @Test func roundTrip() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let entry = PeerEntry(id: "thinkbook-1A2B3C", title: "thinkbook", hostname: "thinkbook",
                              address: "192.168.1.98", isManual: true, acceptsText: false,
                              lastState: .wrongGroupCode, lastOnlineAt: t0, lastUsedAt: t0 - 60)
        try directory.save([entry], now: t0)
        #expect(directory.load(now: t0) == [entry])
    }

    @Test func orderIsLastUsedThenLastOnline() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        // Never used or online, kept because the user added them.
        let peers = [
            peer("never-b", title: "b", userAdded: true),
            peer("online-old", online: t0 - 200),
            peer("used-old", used: t0 - 100, online: t0),
            peer("never-a", title: "a", userAdded: true),
            peer("online-new", online: t0 - 10),
            peer("used-new", used: t0 - 5),
        ]
        try directory.save(peers, now: t0)
        #expect(directory.load(now: t0).map(\.id) == ["used-new", "used-old", "online-new", "online-old", "never-a", "never-b"])
    }

    @Test func atMostThirtyTwoAreKept() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let peers = (0..<40).map { peer("p\($0)", used: t0 - Double($0)) }
        try directory.save(peers, now: t0)
        let loaded = directory.load(now: t0)
        #expect(loaded.count == PeerDirectory.maxEntries)
        #expect(loaded.map(\.id) == (0..<32).map { "p\($0)" })
    }

    @Test func oneEntryPerDeviceTheMostRecent() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        try directory.save([peer("a", used: t0 - 100, title: "old"), peer("b", used: t0 - 50),
                            peer("a", used: t0, title: "new")], now: t0)
        #expect(directory.load(now: t0).map(\.title) == ["new", "b"])
    }

    @Test func missingOrCorruptFileMeansNoPeers() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        #expect(directory.load().isEmpty)

        try Data("[{\"id\": ".utf8).write(to: directory.url)
        #expect(directory.load().isEmpty)

        try Data(#"{"v":2,"peers":[]}"#.utf8).write(to: directory.url)
        #expect(directory.load().isEmpty)

        // Saving over a corrupt file works.
        try directory.save([peer("a", online: t0)])
        #expect(directory.load().map(\.id) == ["a"])
    }

    // MARK: Strangers and expiry

    /// Last seen with another group code, never online with ours, not added by the user.
    func stranger(_ id: String, used: Date? = nil) -> PeerEntry {
        PeerEntry(id: id, title: id, hostname: "\(id).local", lastState: .wrongGroupCode, lastUsedAt: used,
                  addedAt: t0 - 60)
    }

    @Test func strangersAreNotSaved() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let friend = peer("friend", online: t0 - 60)
        try directory.save([stranger("stranger"), friend], now: t0)
        #expect(directory.load(now: t0) == [friend])
        let text = try String(contentsOf: directory.url, encoding: .utf8)
        #expect(!text.contains("stranger"))
    }

    /// A file an older build wrote may list strangers: they are not read.
    @Test func strangersInAnOlderFileAreNotRead() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let json = #"{"v":1,"peers":[{"id":"s","title":"S","hostname":"s","isManual":false,"#
            + #""acceptsText":true,"lastState":"wrongGroupCode"},"#
            + #"{"id":"f","title":"F","hostname":"f","isManual":false,"#
            + #""acceptsText":true,"lastState":"other","lastOnlineAt":"2027-01-15T08:00:00Z"}]}"#
        try Data(json.utf8).write(to: directory.url)
        #expect(directory.load(now: t0).map(\.id) == ["f"])
    }

    /// The laptop whose group code changed: online with us once, so it stays.
    @Test func aDeviceOnceOnlineStaysOnAnotherCode() throws {
        var entry = stranger("laptop")
        entry.lastOnlineAt = t0 - 3600
        #expect(!entry.isStranger)
        #expect(PeerDirectory.kept([entry], now: t0) == [entry])
    }

    /// Added by the user, it stays whatever its code; registered by itself (`isManual` alone), it
    /// does not. Older files have no `isUserAdded`, and there `isManual` decides.
    @Test func whoAddedItDecides() {
        var entry = stranger("x")
        entry.isUserAdded = true
        #expect(!entry.isStranger)
        entry.isUserAdded = nil
        entry.isManual = true
        #expect(!entry.isStranger)
        entry.isUserAdded = false
        #expect(entry.isStranger)
        #expect(PeerDirectory.kept([entry], now: t0).isEmpty)
    }

    /// Never online but not on another code (connecting, unreachable): not a stranger, but kept
    /// only once it has been online with us, been added by the user or been used.
    @Test func neverOnlineOtherIsNotAStranger() {
        var entry = stranger("x")
        entry.lastState = .other
        #expect(!entry.isStranger)
        #expect(!entry.isWorthKeeping)
        #expect(PeerDirectory.kept([entry], now: t0).isEmpty)
    }

    /// What keeps a device that is not a stranger: online with us once, added by the user (in an
    /// older file, `isManual`), or used, also by the sheet in a way the app has not taken in yet
    /// (`pendingUses`). Registering by itself (`isManual` alone, with `isUserAdded` false) does
    /// not.
    @Test func onlineAddedOrUsedIsKept() {
        let seen = PeerEntry(id: "x", title: "x", hostname: "x.local", addedAt: t0 - 60)
        #expect(PeerDirectory.kept([seen], now: t0).isEmpty)
        var registered = seen
        registered.isManual = true
        registered.isUserAdded = false
        #expect(PeerDirectory.kept([registered], now: t0).isEmpty)
        var older = seen
        older.isManual = true
        #expect(PeerDirectory.kept([older], now: t0) == [older])
        for change in [{ (e: inout PeerEntry) in e.lastOnlineAt = t0 - 60 },
                       { (e: inout PeerEntry) in e.isUserAdded = true },
                       { (e: inout PeerEntry) in e.lastUsedAt = t0 - 60 }] {
            var entry = seen
            change(&entry)
            #expect(entry.isWorthKeeping)
            #expect(PeerDirectory.kept([entry], now: t0) == [entry])
        }
        let pending = PeerDirectory.kept([seen], now: t0, pendingUses: ["x": t0 - 60])
        #expect(pending.map(\.id) == ["x"] && pending.first?.lastUsedAt == t0 - 60)
    }

    /// Strangers go before the cap: 40 recently used strangers cannot push a device out.
    @Test func pruningComesBeforeTheCap() {
        let strangers = (0..<40).map { stranger("s\($0)", used: t0 - Double($0)) }
        let friend = peer("friend", online: t0 - 86_400)
        #expect(PeerDirectory.kept(strangers + [friend], now: t0) == [friend])
    }

    @Test(arguments: [
        // (last online, last used, added, kept), in days before t0.
        (31.0, nil, nil, false),
        (31, 29, nil, true),
        (29, 31, nil, true),
        (30, nil, nil, true),
        (nil, nil, nil, true),
        (nil, nil, 31, false),
        (nil, nil, 29, true),
        (-1, nil, nil, true),
        (nil, nil, -1, true),
    ] as [(Double?, Double?, Double?, Bool)])
    func entriesExpireAfterThirtyDays(online: Double?, used: Double?, added: Double?, kept: Bool) {
        let day: TimeInterval = 86_400
        // Added by the user, so that a device never online or used is kept until it expires.
        var entry = peer("x", used: used.map { t0 - $0 * day }, online: online.map { t0 - $0 * day },
                         userAdded: true)
        if let added { entry.addedAt = t0 - added * day }
        #expect(entry.isExpired(at: t0) == !kept)
        #expect(PeerDirectory.kept([entry], now: t0).count == (kept ? 1 : 0))
    }

    @Test func expiryIsExclusive() {
        let entry = peer("x", online: t0)
        #expect(!entry.isExpired(at: t0 + PeerDirectory.expiry))
        #expect(entry.isExpired(at: t0 + PeerDirectory.expiry + 1))
    }

    /// The sheet only reads: an entry that expired since the app last wrote is not listed.
    @Test func expiryAppliesWhenRead() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        try directory.save([peer("a", online: t0)], now: t0)
        #expect(directory.load(now: t0 + 29 * 86_400).map(\.id) == ["a"])
        #expect(directory.load(now: t0 + 31 * 86_400).isEmpty)
    }

    // MARK: Uses the app has not imported yet

    /// Online and used 40 days before t0 as far as the app knows, first saved 60 days before.
    func seenLongAgo(_ id: String) -> PeerEntry {
        var entry = peer(id, used: t0 - 40 * 86_400, online: t0 - 40 * 86_400)
        entry.addedAt = t0 - 60 * 86_400
        return entry
    }

    /// A share queued for `peer` in ready/, or in sending/ when `claimed`.
    func queue(_ outbox: Outbox, to peer: String, createdAt: Date, state: OutboxJob.State = .new,
               claimed: Bool = false) throws {
        let job = OutboxJob(createdAt: createdAt, target: .init(peer: peer, title: peer), payload: .text("hi"),
                            compress: false, lastKnownState: state)
        _ = try outbox.stage(job.id)
        try outbox.writeJob(job, in: .staging)
        try outbox.commit(job.id)
        if claimed { _ = try #require(try outbox.claim(job.id)) }
    }

    /// The finding of 2026-12-09: the sheet sends to the laptop by itself every day and the app
    /// does not run. Only the app writes `lastUsedAt`, so the laptop must not expire 30 days
    /// after the app last saw it, and the sheet's send also puts it first.
    @Test func aMessageTheSheetSentKeepsTheDevice() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let directory = PeerDirectory(root: temp.url)
        try directory.save([seenLongAgo("laptop"), peer("phone", online: t0 - 86_400)], now: t0 - 35 * 86_400)
        #expect(directory.load(now: t0).map(\.id) == ["phone"])

        try SentNotesJournal(root: temp.url)
            .record(SentNote(id: UUID(), peer: "laptop", text: "hi", sentAt: t0 - 86_400))
        let uses = PeerDirectory.pendingUses(outbox: outbox)
        #expect(uses == ["laptop": t0 - 86_400])
        let loaded = directory.load(now: t0, pendingUses: uses)
        #expect(loaded.map(\.id) == ["laptop", "phone"])
        #expect(loaded.first?.lastUsedAt == t0 - 86_400)
    }

    /// Files the sheet delivered by itself, and shares it queued for the app (ready/ or sending/),
    /// count as use like the app counts them (`peerUsed`, `noteTargetsUsed`). A finished or
    /// declined share does not, and the latest use of a device wins.
    @Test func filesSentAndSharesQueuedCountToo() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let directory = PeerDirectory(root: temp.url)
        let ids = ["files", "queued", "claimed", "finished", "declined"]
        try directory.save(ids.map(seenLongAgo), now: t0 - 35 * 86_400)

        let journal = try SentFilesJournal(root: temp.url)
        try journal.record(SentFilesRecord(id: UUID(), peer: "files", items: 1, bytes: 1, sentAt: t0 - 3 * 86_400))
        try journal.record(SentFilesRecord(id: UUID(), peer: "files", items: 1, bytes: 1, sentAt: t0 - 86_400))
        try queue(outbox, to: "queued", createdAt: t0 - 2 * 86_400)
        try queue(outbox, to: "claimed", createdAt: t0 - 4 * 86_400, state: .waiting, claimed: true)
        try queue(outbox, to: "finished", createdAt: t0 - 2 * 86_400, state: .finished)
        try queue(outbox, to: "declined", createdAt: t0 - 2 * 86_400, state: .declined, claimed: true)

        let uses = PeerDirectory.pendingUses(outbox: outbox)
        #expect(uses == ["files": t0 - 86_400, "queued": t0 - 2 * 86_400, "claimed": t0 - 4 * 86_400])
        #expect(directory.load(now: t0, pendingUses: uses).map(\.id) == ["files", "queued", "claimed"])
    }

    /// A use never adds a device (one forgotten, or a stranger never saved), never makes a
    /// stranger kept, and never moves `lastUsedAt` back.
    @Test func aUseOnlyMovesLastUsedForward() {
        let other = stranger("stranger")
        let recent = peer("recent", used: t0 - 60)
        let kept = PeerDirectory.kept([recent, other], now: t0,
                                      pendingUses: ["recent": t0 - 3600, "stranger": t0, "forgotten": t0])
        #expect(kept == [recent])
    }

    @Test func newFieldsRoundTripAndOlderFilesDecode() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        var entry = peer("a", online: t0)
        entry.addedAt = t0 - 100
        entry.isUserAdded = true
        try directory.save([entry], now: t0)
        #expect(directory.load(now: t0) == [entry])

        let json = #"{"v":1,"peers":[{"id":"a","title":"A","hostname":"a","isManual":true,"#
            + #""acceptsText":true,"lastState":"wrongGroupCode"}]}"#
        try Data(json.utf8).write(to: directory.url)
        let old = try #require(directory.load(now: t0).first)
        #expect(old.addedAt == nil && old.isUserAdded == nil)
    }

    @Test func unknownStateReadsAsOther() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let json = #"{"v":1,"peers":[{"id":"a","title":"A","hostname":"a","isManual":false,"#
            + #""acceptsText":true,"lastState":"sleeping","lastOnlineAt":"2027-01-15T08:00:00Z"}]}"#
        try Data(json.utf8).write(to: directory.url)
        #expect(directory.load().map(\.lastState) == [.other])
    }
}

@Suite struct PresenceTests {
    @Test func foregroundExpiresAfterItsLease() throws {
        let temp = try TempDir()
        let file = PresenceFile(root: temp.url)
        let presence = Presence.foreground(now: t0, pid: 123)
        #expect(presence.reachableUntil == t0 + 60)
        try file.write(presence)
        #expect(file.read() == presence)
        #expect(file.isReachable(now: t0))
        #expect(file.isReachable(now: t0 + Presence.refreshInterval))
        #expect(file.isReachable(now: t0 + 59))
        #expect(!file.isReachable(now: t0 + 60))
        #expect(!file.isReachable(now: t0 + 3600))
    }

    @Test func graceEndsWhenItEnds() throws {
        let temp = try TempDir()
        let file = PresenceFile(root: temp.url)
        try file.write(.grace(until: t0 + 20, now: t0))
        #expect(file.isReachable(now: t0 + 19))
        #expect(!file.isReachable(now: t0 + 20))
    }

    @Test func suspendedIsNeverReachable() throws {
        let temp = try TempDir()
        let file = PresenceFile(root: temp.url)
        try file.write(Presence(phase: .suspended, reachableUntil: t0 + 600, updatedAt: t0))
        #expect(!file.isReachable(now: t0))
        try file.write(.suspended(now: t0))
        #expect(!file.isReachable(now: t0 - 1))
    }

    @Test func missingOrCorruptFileIsNotReachable() throws {
        let temp = try TempDir()
        let file = PresenceFile(root: temp.url)
        #expect(file.read() == nil)
        #expect(!file.isReachable(now: t0))
        try Data(#"{"phase":"foreground","reachableUntil":"#.utf8).write(to: file.url)
        #expect(file.read() == nil)
        #expect(!file.isReachable(now: t0))
        try Data(#"{"phase":"hovering","reachableUntil":"2099-01-01T00:00:00Z","updatedAt":"2027-01-15T08:00:00Z","pid":1}"#
            .utf8).write(to: file.url)
        #expect(!file.isReachable(now: t0))
    }

    @Test func fileShape() throws {
        let temp = try TempDir()
        let file = PresenceFile(root: temp.url)
        try file.write(.foreground(now: t0, pid: 77))
        let json = String(decoding: try Data(contentsOf: file.url), as: UTF8.self)
        #expect(json == #"{"phase":"foreground","pid":77,"reachableUntil":"2027-01-15T08:01:00Z","updatedAt":"2027-01-15T08:00:00Z"}"#)
    }
}

@Suite struct NoticeKeysTests {
    @Test func keys() throws {
        let id = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        #expect(NoticeKeys.category == "OUTBOX_READY")
        #expect(NoticeKeys.jobKey == "outboxJob")
        #expect(NoticeKeys.requestID(for: id) == "outbox.00000000-0000-4000-8000-000000000001")
        #expect(NoticeKeys.job(in: [NoticeKeys.jobKey: id.uuidString]) == id)
        #expect(NoticeKeys.job(in: ["peer": "x"]) == nil)
        #expect(NoticeKeys.job(in: [NoticeKeys.jobKey: "not a uuid"]) == nil)
    }
}

@Suite struct PeerRouteTests {
    func reachable(_ change: (inout PeerEntry) -> Void = { _ in }) -> PeerEntry {
        var entry = PeerEntry(id: "THINKBOOK-1", title: "Andrii", hostname: "thinkbook", address: "192.168.1.98",
                              acceptsText: true, lastState: .online, lastOnlineAt: t0, port: 42000, authPort: 42001,
                              apiVersion: "2")
        change(&entry)
        return entry
    }

    /// A peers.json written before the ports were stored still reads, without a route.
    @Test func oldFilesStillDecode() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let json = #"{"v":1,"peers":[{"id":"a","title":"A","hostname":"a","address":"10.0.0.2","isManual":false,"#
            + #""acceptsText":true,"lastState":"online","lastOnlineAt":"2027-01-15T08:00:00Z"}]}"#
        try Data(json.utf8).write(to: directory.url)
        let loaded = try #require(directory.load(now: t0).first)
        #expect(loaded.port == nil && loaded.authPort == nil && loaded.apiVersion == nil)
        #expect(loaded.directRoute == nil)
    }

    @Test func newFieldsRoundTrip() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        try directory.save([reachable()], now: t0)
        #expect(directory.load(now: t0) == [reachable()])
        let text = try String(contentsOf: directory.url, encoding: .utf8)
        #expect(text.contains(#""authPort":42001"#) && text.contains(#""port":42000"#) && text.contains(#""apiVersion":"2""#))
    }

    @Test func routeForAUsableDevice() {
        #expect(reachable().directRoute == DirectRoute(address: "192.168.1.98", port: 42000, authPort: 42001,
                                                       hostname: "thinkbook"))
    }

    @Test func noRouteUnlessEverythingIsKnown() {
        #expect(reachable { $0.apiVersion = "1" }.directRoute == nil)
        #expect(reachable { $0.apiVersion = nil }.directRoute == nil)
        #expect(reachable { $0.port = nil }.directRoute == nil)
        #expect(reachable { $0.authPort = nil }.directRoute == nil)
        #expect(reachable { $0.port = 0 }.directRoute == nil)
        #expect(reachable { $0.authPort = 0 }.directRoute == nil)
        #expect(reachable { $0.address = nil }.directRoute == nil)
        #expect(reachable { $0.address = "" }.directRoute == nil)
        #expect(reachable { $0.hostname = " " }.directRoute == nil)
        #expect(reachable { $0.lastState = .wrongGroupCode }.directRoute == nil)
        #expect(reachable { $0.acceptsText = false }.directRoute == nil)
        #expect(reachable { $0.lastOnlineAt = nil }.directRoute == nil)
        // Not online now is fine: the sheet finds out by dialling.
        #expect(reachable { $0.lastState = .other }.directRoute != nil)
    }

    /// Files need everything a message does except `acceptsText`.
    @Test func fileRouteIsDirectRouteWithoutMessages() {
        #expect(reachable().fileRoute == reachable().directRoute)
        #expect(reachable { $0.acceptsText = false }.fileRoute
            == FileRoute(address: "192.168.1.98", port: 42000, authPort: 42001, hostname: "thinkbook"))
        #expect(reachable { $0.apiVersion = "1" }.fileRoute == nil)
        #expect(reachable { $0.lastState = .wrongGroupCode }.fileRoute == nil)
        #expect(reachable { $0.lastOnlineAt = nil }.fileRoute == nil)
        #expect(reachable { $0.port = 0 }.fileRoute == nil)
        #expect(reachable { $0.hostname = "" }.fileRoute == nil)
    }
}

/// What the app renders for the sheet's rows: the host name to show, the machine line and the
/// symbol. The raw host name stays what the route checks.
@Suite struct PeerDisplayTests {
    @Test func displayFieldsRoundTrip() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let entry = PeerEntry(id: "THINKBOOK-1", title: "Andrii Shellestov", hostname: "thinkbook", lastOnlineAt: t0,
                              host: "thinkbook", machine: "thinkbook · Linux", symbol: "pc", kind: "Linux")
        try directory.save([entry])
        #expect(directory.load() == [entry])
        let text = try String(contentsOf: directory.url, encoding: .utf8)
        #expect(text.contains(#""machine":"thinkbook · Linux""#) && text.contains(#""symbol":"pc""#))
        #expect(text.contains(#""kind":"Linux""#))
    }

    /// A peers.json written before device types reads with the new fields nil.
    @Test func oldEntriesHaveNoDisplayFields() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let json = #"{"v":1,"peers":[{"id":"a","title":"iPad","hostname":"iOS-device","isManual":false,"#
            + #""acceptsText":true,"lastState":"online","lastOnlineAt":"2027-01-15T08:00:00Z"}]}"#
        try Data(json.utf8).write(to: directory.url)
        let loaded = try #require(directory.load().first)
        #expect(loaded.host == nil && loaded.machine == nil && loaded.symbol == nil && loaded.kind == nil)
        #expect(loaded.shownHost == nil)
    }

    @Test func shownHost() {
        func entry(_ hostname: String, host: String?) -> PeerEntry {
            PeerEntry(id: "x", title: "iPad", hostname: hostname, host: host)
        }
        #expect(entry("iOS-device", host: "Andrews-iPad").shownHost == "Andrews-iPad")
        #expect(entry("thinkbook", host: "").shownHost == nil)
        #expect(entry("thinkbook", host: nil).shownHost == "thinkbook")
        for placeholder in ["iOS-device", "IOS-DEVICE", "apple-device", "localhost", "", "  "] {
            #expect(entry(placeholder, host: nil).shownHost == nil)
        }
    }

    /// The route still pins the certificate to the raw host name, never the shown one.
    @Test func routeUsesTheRawHostName() {
        let entry = PeerEntry(id: "IOS-DEVICE-1", title: "iPhone", hostname: "iOS-device", address: "192.168.1.20",
                              acceptsText: true, lastState: .online, lastOnlineAt: t0, port: 42000, authPort: 42001,
                              apiVersion: "2", host: "Andrews-iPhone", machine: "Andrews-iPhone", symbol: "iphone")
        #expect(entry.directRoute?.hostname == "iOS-device")
    }
}

/// How the app folds a snapshot into an entry: when the title follows it, and when what
/// discovery found is kept.
@Suite struct PeerEntryTakeTests {
    typealias Look = PeerEntry.Look

    /// The Simulator's entry from an older build: never online, titled by the Mac's host name.
    @Test func neverOnlineEntryTakesTheNewTitle() {
        var entry = PeerEntry(id: "DESKTOP-RSEBF7F-1", title: "DESKTOP-RSEBF7F", hostname: "DESKTOP-RSEBF7F",
                              lastState: .wrongGroupCode)
        entry.take(Look(title: "iPhone-15-Simulator", host: "iPhone-15-Simulator", kind: "iPhone", symbol: "iphone",
                        fromDiscovery: true), isOnline: false)
        #expect(entry.title == "iPhone-15-Simulator")
        #expect(entry.host == "iPhone-15-Simulator" && entry.kind == "iPhone" && entry.symbol == "iphone")
    }

    /// First recorded from a registration ("iOS-device"), then found by discovery.
    @Test func neverOnlineEntryFollowsDiscovery() {
        var entry = PeerEntry(id: "IOS-DEVICE-1", title: "iOS-device", hostname: "iOS-device",
                              lastState: .wrongGroupCode)
        entry.take(Look(title: "iOS-device", host: nil, kind: nil, symbol: "desktopcomputer", fromDiscovery: false),
                   isOnline: false)
        #expect(entry.title == "iOS-device" && entry.host == "" && entry.kind == "")
        entry.take(Look(title: "Andrews-iPad", host: "Andrews-iPad", kind: "iPad", symbol: "ipad", fromDiscovery: true),
                   isOnline: false)
        #expect(entry.title == "Andrews-iPad" && entry.host == "Andrews-iPad" && entry.symbol == "ipad")
    }

    /// A name learnt online is not replaced by the host name a later snapshot falls back to.
    @Test func nameLearntOnlineStays() {
        var entry = PeerEntry(id: "THINKBOOK-1", title: "thinkbook", hostname: "thinkbook")
        entry.take(Look(title: "Andrii Shellestov", host: "thinkbook", kind: "Linux", symbol: "pc", fromDiscovery: true),
                   isOnline: true)
        entry.lastOnlineAt = t0
        entry.take(Look(title: "thinkbook", host: "thinkbook", kind: "Linux", symbol: "pc", fromDiscovery: true),
                   isOnline: false)
        #expect(entry.title == "Andrii Shellestov" && entry.host == "thinkbook" && entry.kind == "Linux")
    }

    /// Our iPad dialled by address on a cold launch: no SRV target, no stated kind.
    @Test func byAddressSnapshotKeepsWhatDiscoveryFound() {
        let found = PeerEntry(id: "IOS-DEVICE-1", title: "iPad", hostname: "iOS-device", lastState: .online,
                              lastOnlineAt: t0, host: "Andrews-iPad", machine: "Andrews-iPad", symbol: "ipad",
                              kind: "iPad")
        var entry = found
        entry.take(Look(title: "iPad", host: nil, kind: nil, symbol: "desktopcomputer", fromDiscovery: false),
                   isOnline: true)
        #expect(entry == found)

        // Upstream by address: its host name is known, its kind only from discovery.
        var upstream = PeerEntry(id: "THINKBOOK-1", title: "Andrii Shellestov", hostname: "thinkbook",
                                 lastOnlineAt: t0, host: "thinkbook", machine: "thinkbook · Linux", symbol: "pc",
                                 kind: "Linux")
        upstream.take(Look(title: "Andrii Shellestov", host: "thinkbook", kind: nil, symbol: "desktopcomputer",
                           fromDiscovery: false), isOnline: true)
        #expect(upstream.host == "thinkbook" && upstream.kind == "Linux" && upstream.symbol == "pc")
    }

    /// While it keeps what discovery found, a never-online entry keeps its title too.
    @Test func byAddressSnapshotKeepsTheTitleOfANeverOnlineEntry() {
        var entry = PeerEntry(id: "IOS-DEVICE-1", title: "Andrews-iPad", hostname: "iOS-device",
                              lastState: .wrongGroupCode, host: "Andrews-iPad", machine: "iPad", symbol: "ipad",
                              kind: "iPad")
        entry.take(Look(title: "iOS-device", host: nil, kind: nil, symbol: "desktopcomputer", fromDiscovery: false),
                   isOnline: false)
        #expect(entry.title == "Andrews-iPad" && entry.host == "Andrews-iPad" && entry.symbol == "ipad")
    }

    /// What a by-address snapshot does know still wins: a real host name, a guessed type.
    @Test func byAddressSnapshotSetsWhatItKnows() {
        var entry = PeerEntry(id: "X-1", title: "Alex Doe", hostname: "old-name", lastOnlineAt: t0,
                              host: "old-name", machine: "old-name", symbol: "desktopcomputer", kind: "")
        entry.take(Look(title: "Alex Doe", host: "DESKTOP-ABC1234", kind: "Windows", symbol: "pc", fromDiscovery: false),
                   isOnline: true)
        #expect(entry.host == "DESKTOP-ABC1234" && entry.kind == "Windows" && entry.symbol == "pc")
    }

    /// With nothing drawn yet (a new entry, an older file), a by-address snapshot fills it in.
    @Test func byAddressSnapshotFillsANewEntry() {
        var entry = PeerEntry(id: "IOS-DEVICE-1", title: "iPad", hostname: "iOS-device", lastOnlineAt: t0)
        entry.take(Look(title: "iPad", host: nil, kind: nil, symbol: "desktopcomputer", fromDiscovery: false),
                   isOnline: true)
        #expect(entry.host == "" && entry.kind == "" && entry.symbol == "desktopcomputer")
    }

    /// Discovery that states nothing means nothing is known: it replaces what was there.
    @Test func discoveryReplacesEvenWithNothing() {
        var entry = PeerEntry(id: "X-1", title: "Alex Doe", hostname: "gaming-rig", lastOnlineAt: t0,
                              host: "DESKTOP-ABC1234", machine: "DESKTOP-ABC1234 · Windows", symbol: "pc",
                              kind: "Windows")
        entry.take(Look(title: "gaming-rig", host: "gaming-rig", kind: nil, symbol: "desktopcomputer",
                        fromDiscovery: true), isOnline: false)
        #expect(entry.title == "Alex Doe")
        #expect(entry.host == "gaming-rig" && entry.kind == "" && entry.symbol == "desktopcomputer")
    }
}
