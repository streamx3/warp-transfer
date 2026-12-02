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
        let entry = PeerEntry(id: "THINKBOOK-1", title: "Andrii Shellestov", hostname: "thinkbook",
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
            + #""acceptsText":true,"lastState":"online"}]}"#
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
