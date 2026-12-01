// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct PeerDirectoryTests {
    func peer(_ id: String, used: Date? = nil, online: Date? = nil, title: String? = nil) -> PeerEntry {
        PeerEntry(id: id, title: title ?? id, hostname: "\(id).local", lastOnlineAt: online, lastUsedAt: used)
    }

    @Test func roundTrip() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let entry = PeerEntry(id: "thinkbook-1A2B3C", title: "thinkbook", hostname: "thinkbook",
                              address: "192.168.1.98", isManual: true, acceptsText: false,
                              lastState: .wrongGroupCode, lastOnlineAt: t0, lastUsedAt: t0 - 60)
        try directory.save([entry])
        #expect(directory.load() == [entry])
    }

    @Test func orderIsLastUsedThenLastOnline() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let peers = [
            peer("never-b", title: "b"),
            peer("online-old", online: t0 - 200),
            peer("used-old", used: t0 - 100, online: t0),
            peer("never-a", title: "a"),
            peer("online-new", online: t0 - 10),
            peer("used-new", used: t0 - 5),
        ]
        try directory.save(peers)
        #expect(directory.load().map(\.id) == ["used-new", "used-old", "online-new", "online-old", "never-a", "never-b"])
    }

    @Test func atMostThirtyTwoAreKept() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let peers = (0..<40).map { peer("p\($0)", used: t0 - Double($0)) }
        try directory.save(peers)
        let loaded = directory.load()
        #expect(loaded.count == PeerDirectory.maxEntries)
        #expect(loaded.map(\.id) == (0..<32).map { "p\($0)" })
    }

    @Test func oneEntryPerDeviceTheMostRecent() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        try directory.save([peer("a", used: t0 - 100, title: "old"), peer("b", used: t0 - 50),
                            peer("a", used: t0, title: "new")])
        #expect(directory.load().map(\.title) == ["new", "b"])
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
        try directory.save([peer("a")])
        #expect(directory.load().map(\.id) == ["a"])
    }

    @Test func unknownStateReadsAsOther() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        let json = #"{"v":1,"peers":[{"id":"a","title":"A","hostname":"a","isManual":false,"#
            + #""acceptsText":true,"lastState":"sleeping"}]}"#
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
        let loaded = try #require(directory.load().first)
        #expect(loaded.port == nil && loaded.authPort == nil && loaded.apiVersion == nil)
        #expect(loaded.directRoute == nil)
    }

    @Test func newFieldsRoundTrip() throws {
        let temp = try TempDir()
        let directory = PeerDirectory(root: temp.url)
        try directory.save([reachable()])
        #expect(directory.load() == [reachable()])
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
}
