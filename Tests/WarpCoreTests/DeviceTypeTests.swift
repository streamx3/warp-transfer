// SPDX-License-Identifier: MPL-2.0

import dnssd
import Foundation
import Synchronization
import Testing
import WarpWire
@testable import WarpCore
#if canImport(AppKit)
import AppKit
#endif

/// Device names, host names and types: what our TXT record says, and how a peer is shown.
@Suite struct DeviceTypeTests {
    // MARK: Tokens

    @Test func tokensRoundTrip() {
        #expect(DeviceKind.allCases.count == 11)
        for kind in DeviceKind.allCases {
            #expect(DeviceKind(token: kind.token) == kind)
        }
    }

    @Test(arguments: ["MacBook", " macbook", "macbook ", "macbook-pro", "", "toaster", "macbookmacbookmac", "IPAD"])
    func onlyExactTokensAreKinds(token: String) {
        #expect(DeviceKind(token: token) == nil)
    }

    // MARK: Detecting our own kind

    @Test(arguments: [
        ("MacBook Pro (14-inch, 2021)", "MacBookPro18,3", true, DeviceKind.macbook),
        ("MacBook Air (M2, 2022)", "Mac14,2", true, .macbook),
        ("Mac mini (2023)", "Mac14,3", false, .macmini),
        ("Mac Studio (2022)", "Mac13,1", false, .macstudio),
        ("Mac Pro (2023)", "Mac14,8", false, .macpro),
        ("iMac (24-inch, M1, 2021)", "iMac21,1", false, .imac),
        ("Apple Virtual Machine 1", "VirtualMac2,1", false, .mac),
    ] as [(String?, String?, Bool, DeviceKind)])
    func macsByProductName(name: String?, model: String?, battery: Bool, kind: DeviceKind) {
        #expect(DeviceKind.classifyMac(productName: name, model: model, hasInternalBattery: battery) == kind)
    }

    /// Intel Macs have no product name in the device tree; their model identifiers say more.
    @Test(arguments: [
        ("MacBookAir7,2", true, DeviceKind.macbook),
        ("iMacPro1,1", false, .imac),
        ("Macmini8,1", false, .macmini),
        ("MacPro7,1", false, .macpro),
        ("Mac15,3", true, .macbook),
        ("Mac14,3", false, .mac),
    ])
    func macsByModel(model: String, battery: Bool, kind: DeviceKind) {
        #expect(DeviceKind.classifyMac(productName: nil, model: model, hasInternalBattery: battery) == kind)
        #expect(DeviceKind.classifyMac(productName: nil, model: nil, hasInternalBattery: battery) == (battery ? .macbook : .mac))
    }

    @Test func phonesAndTablets() {
        #expect(DeviceKind.classifyApple(machine: "iPhone17,1") == .iphone)
        #expect(DeviceKind.classifyApple(machine: "iPhone15,4") == .iphone)
        #expect(DeviceKind.classifyApple(machine: "iPad13,4") == .ipad)
        for other in ["arm64", "RealityDevice14,1", "x86_64", ""] {
            #expect(DeviceKind.classifyApple(machine: other) == nil)
        }
    }

    #if os(macOS)
    @Test func thisMacKnowsItsKind() throws {
        let kind = try #require(DeviceKind.current)
        #expect(kind.isApple)
        #expect(![DeviceKind.iphone, .ipad].contains(kind))
    }
    #endif

    // MARK: The Simulator's host name

    @Test func simulatorHostName() {
        #expect(HostName.simulatorName(environment: ["SIMULATOR_DEVICE_NAME": "iPhone 15"]) == "iPhone-15-Simulator")
        #expect(HostName.simulatorName(environment: ["SIMULATOR_DEVICE_NAME": "iPad Pro 13-inch (M4)"])
                == "iPad-Pro-13-inch-M4-Simulator")
        #expect(HostName.simulatorName(environment: [:]) == "iOS-Simulator")
        #expect(HostName.simulatorName(environment: ["SIMULATOR_DEVICE_NAME": "  "]) == "iOS-Simulator")
    }

    // MARK: Stated and guessed types

    static let zeroconfTarget = "THINKBOOK-00C2E6C4B5A5113047ED._warpinator._tcp.local."

    @Test func statedWinsOverEveryGuess() {
        let t = DeviceType.resolve(stated: .ipad, srvTarget: Self.zeroconfTarget, hostname: "DESKTOP-ABC1234")
        #expect(t == DeviceType(kind: .ipad, basis: .stated))
        #expect(t?.detail == "iPad")
        #expect(t?.reason == nil)
    }

    @Test func upstreamsAnnouncementMeansLinux() {
        for target in [Self.zeroconfTarget, String(Self.zeroconfTarget.dropLast()), Self.zeroconfTarget.lowercased()] {
            let t = DeviceType.resolve(stated: nil, srvTarget: target, hostname: "thinkbook")
            #expect(t == DeviceType(kind: .linux, basis: .announcement))
        }
        let t = DeviceType.resolve(stated: nil, srvTarget: Self.zeroconfTarget, hostname: "thinkbook")
        #expect(t?.detail == "Probably Linux")
        #expect(t?.reason == "Guessed from how it announces itself on the network.")
    }

    @Test func windowsDefaultNames() {
        let t = DeviceType.resolve(stated: nil, srvTarget: "Andrews-iPhone.local.", hostname: "DESKTOP-ABC1234")
        #expect(t == DeviceType(kind: .windows, basis: .hostName))
        #expect(t?.detail == "Probably Windows")
        #expect(t?.reason == "Guessed from its host name.")
        for name in ["LAPTOP-AB12CD34", "desktop-abc1234", "DESKTOP-RSEBF7F"] {
            #expect(DeviceType.resolve(stated: nil, srvTarget: nil, hostname: name)?.kind == .windows)
        }
        for name in ["DESKTOP-ABC12", "DESKTOP-ABC123456", "DESKTOP-ABC-123", "DESKTOP-ABC 123", "thinkbook",
                     "MacBook-Pro-2", "DESKTOP", "", "XDESKTOP-ABC1234"] {
            #expect(DeviceType.resolve(stated: nil, srvTarget: nil, hostname: name) == nil)
        }
    }

    /// The Apple product symbols may refer only to that product, so an Apple kind is never guessed.
    @Test func appleKindsOnlyWhenStated() {
        let targets: [String?] = [nil, Self.zeroconfTarget, "Andrews-iPhone.local.", "iMac.local."]
        let hosts = ["MacBook-Pro-2", "iPhone", "iPad", "iMac", "DESKTOP-ABC1234", "iOS-device", "Mac-mini"]
        for target in targets {
            for host in hosts {
                for stated in [nil] + DeviceKind.allCases.map(Optional.some) {
                    guard let t = DeviceType.resolve(stated: stated, srvTarget: target, hostname: host) else { continue }
                    if t.kind.isApple { #expect(t.basis == .stated) }
                }
            }
        }
    }

    // MARK: Host names from the SRV target

    @Test func networkHostFromTheTarget() {
        #expect(DeviceNames.networkHost(srvTarget: "Andrews-iPhone.local.", ident: "IOS-DEVICE-1") == "Andrews-iPhone")
        #expect(DeviceNames.networkHost(srvTarget: "Andrews-iPhone.local", ident: "IOS-DEVICE-1") == "Andrews-iPhone")
        let refused: [String?] = [
            Self.zeroconfTarget, "localhost.", "LocalHost.local.", "bad name.local.", "a\u{202E}b.local.",
            String(repeating: "a", count: 64) + ".local.", "IOS-DEVICE-1.local.", "ios-device-1.local.",
            ".local.", "", nil, String(repeating: "a.", count: 150),
        ]
        for target in refused {
            #expect(DeviceNames.networkHost(srvTarget: target, ident: "IOS-DEVICE-1") == nil)
        }
        #expect(DeviceNames.networkHost(srvTarget: String(repeating: "a", count: 63) + ".local.", ident: "x") != nil)
    }

    // MARK: Titles

    func peer(_ displayName: String = "", host: String, target: String? = nil, kind: DeviceKind? = nil,
              id: String = "IOS-DEVICE-047F207C85DE73BE1510") -> PeerSnapshot {
        PeerSnapshot(id: ConnectID(rawValue: id), hostname: host, displayName: displayName,
                     statedKind: kind, srvTarget: target)
    }

    @Test func titles() {
        #expect(peer("Andrii Shellestov", host: "thinkbook").title == "Andrii Shellestov")
        for empty in ["", "Unknown", "   "] {
            #expect(peer(empty, host: "thinkbook").title == "thinkbook")
        }
        #expect(peer("  Alex  ", host: "thinkbook").title == "Alex")
        #expect(peer(host: "iOS-device", target: "Andrews-iPad.local.").title == "Andrews-iPad")
        #expect(peer(host: "iOS-device", kind: .ipad).title == "iPad")
        #expect(peer(host: "iOS-device").title == "iOS-device")
        #expect(peer(host: "", id: "MINTBOX-0011").title == "MINTBOX-0011")
        #expect(peer("evil\u{202E}name", host: "x").title == "evil\\u{202E}name")
    }

    @Test func placeholderHostsAreNotShown() {
        for host in ["IOS-DEVICE", "iOS-device", "apple-device", "localhost", "", " "] {
            #expect(peer(host: host).shownHost == nil)
            #expect(peer(host: host, target: "Andrews-iPhone.local.").shownHost == "Andrews-iPhone")
        }
        #expect(peer(host: "thinkbook", target: Self.zeroconfTarget).shownHost == "thinkbook")
        #expect(peer(host: "thinkbook", target: "elsewhere.local.").shownHost == "thinkbook")
        #expect(peer(host: "a\u{1B}b").shownHost == "a\\u{1B}b")
    }

    @Test func symbols() {
        #expect(peer(host: "thinkbook", target: Self.zeroconfTarget).symbolName == "pc")
        #expect(peer(host: "MacBook-Pro-2", kind: .macbook).symbolName == "macbook")
        #expect(peer(host: "mint-vm").symbolName == "desktopcomputer")
    }

    // MARK: The machine line

    @Test(arguments: [
        ("Andrii Shellestov", "thinkbook", "Linux", "thinkbook · Linux"),
        ("thinkbook", "thinkbook", "Linux", "Linux"),
        ("iPhone", "Andrews-iPhone", "iPhone", "Andrews-iPhone"),
        ("Andrews-iPhone", "Andrews-iPhone", "iPhone", "iPhone"),
        ("Andrew Shelestov", "MacBook-Pro-2", "MacBook", "MacBook-Pro-2 · MacBook"),
        ("DESKTOP-ABC1234", "DESKTOP-ABC1234", "Windows", "Windows"),
        ("Alex Doe", "DESKTOP-ABC1234", "Windows", "DESKTOP-ABC1234 · Windows"),
        ("iPad", nil, "iPad", ""),
        ("mintbox", "mintbox", nil, ""),
        ("Linux", "linux", "Linux", ""),
        ("André", "andre", nil, ""),
        ("iPhone-15-Simulator", "iPhone-15-Simulator", "iPhone", "iPhone"),
        ("Work Mac", "MacBook-Pro-2", "MacBook", "MacBook-Pro-2 · MacBook"),
        ("Alex", nil, nil, ""),
    ] as [(String, String?, String?, String)])
    func machineLines(title: String, host: String?, type: String?, line: String) {
        #expect(DeviceNames.machineLine(title: title, host: host, type: type) == line)
    }

    @Test func machineLineOfASnapshot() {
        let upstream = peer("Andrii Shellestov", host: "thinkbook", target: Self.zeroconfTarget)
        #expect(upstream.machineLine == "thinkbook · Linux")
        #expect(peer(host: "thinkbook", target: Self.zeroconfTarget).machineLine == "Linux")
        let phone = peer("iPhone", host: "iOS-device", target: "Andrews-iPhone.local.", kind: .iphone)
        #expect(phone.title == "iPhone")
        #expect(phone.machineLine == "Andrews-iPhone")
        // Computed against another title, as the app does for the one it stored.
        #expect(phone.machineLine(title: "Andrews-iPhone") == "iPhone")
        #expect(peer("Alex Doe", host: "gaming-rig").machineLine == "gaming-rig")
    }

    // MARK: The TXT record

    @Test func realRecordKeys() {
        let plain = DNSSDDiscovery.realTXT(hostname: "MacBook-Pro-2", authPort: 42001, deviceKind: .macbook, alternate: false)
        #expect(plain.map(\.0) == ["hostname", "api-version", "auth-port", "type", "device-type"])
        #expect(plain.map(\.1) == ["MacBook-Pro-2", "2", "42001", "real", "macbook"])
        let other = DNSSDDiscovery.realTXT(hostname: "MacBook-Pro-2", authPort: 42001, deviceKind: .macbook, alternate: true)
        #expect(other.map(\.0) == ["hostname", "type", "api-version", "auth-port", "device-type"])
        #expect(DNSSDDiscovery.encodeTXT(plain) != DNSSDDiscovery.encodeTXT(other))
        #expect(DNSSDDiscovery.encodeTXT(plain).count == DNSSDDiscovery.encodeTXT(other).count)
    }

    /// Without a kind the record is exactly what it was before device types.
    @Test func realRecordWithoutAKind() {
        let plain = DNSSDDiscovery.realTXT(hostname: "iOS-device", authPort: 42001, deviceKind: nil, alternate: false)
        #expect(plain.map(\.0) == ["hostname", "api-version", "auth-port", "type"])
        let other = DNSSDDiscovery.realTXT(hostname: "iOS-device", authPort: 42001, deviceKind: nil, alternate: true)
        #expect(other.map(\.0) == ["hostname", "type", "api-version", "auth-port"])
        #expect(DNSSDDiscovery.encodeTXT(plain) != DNSSDDiscovery.encodeTXT(other))
        let bytes = DNSSDDiscovery.encodeTXT(plain)
        #expect(bytes == Array("\u{13}hostname=iOS-device\u{0D}api-version=2\u{0F}auth-port=42001\u{09}type=real".utf8))
    }

    @Test func flushRecordIsUnchanged() {
        let flush = DNSSDDiscovery.flushTXT(hostname: "MacBook-Pro-2")
        #expect(flush.map(\.0) == ["hostname", "type"])
        #expect(flush.map(\.1) == ["MacBook-Pro-2", "flush"])
    }

    @Test func readingTheRecord() {
        func read(_ entries: [String], host: String? = "Alices-MacBook.local.") -> DiscoveredService {
            let bytes = entries.flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
            var s = DiscoveredService(ident: ConnectID(rawValue: "A-1"), hostname: nil, apiVersion: "1", authPort: 0,
                                      port: 0, isFlush: false, addresses: [])
            DNSSDDiscovery.read(DNSSDDiscovery.parseTXT(bytes), host: host, port: 42000, into: &s)
            return s
        }
        let base = ["hostname=alices-macbook", "api-version=2", "auth-port=42001", "type=real"]
        let s = read(base + ["device-type=ipad"])
        #expect(s.deviceKind == .ipad)
        #expect(s.hostname == "alices-macbook" && s.apiVersion == "2" && s.authPort == 42001 && s.port == 42000)
        #expect(s.target == "Alices-MacBook.local.")
        #expect(s.isUsable == false)  // no address yet
        #expect(read(base + ["device-type=IPAD"]).deviceKind == nil)
        #expect(read(base + ["device-type=toaster"]).deviceKind == nil)
        #expect(read(base).deviceKind == nil)
        #expect(read(base + ["device-type=ipad", "device-type=macbook"]).deviceKind == .ipad)
        #expect(read(base, host: nil).target == nil)
        #expect(read(base, host: String(repeating: "a", count: 256)).target == nil)
        #expect(!read(["hostname=x", "type=flush"]).isUsable)
    }

    // MARK: Symbols

    #if canImport(AppKit)
    @Test func everySymbolExists() {
        for name in DeviceKind.allCases.map(\.symbolName) + ["desktopcomputer"] {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }
    #endif
}

/// Refresh Devices restarts the DNS-SD browse (`DNSSDDiscovery.restartBrowsing`). Driven here
/// without mDNSResponder: the replies are fed in on the discovery queue.
extension WarpSession {
    func setDiscoveryForTest(_ d: DNSSDDiscovery) { discovery = d }
}

@Suite struct BrowseRestartTests {
    static let name = "PEER-000000000000000000000001"
    static let id = ConnectID(rawValue: name)
    static let v4 = IPAddress("192.168.1.5")!
    static let v6 = IPAddress("2001:db8::5")!

    /// The records a discovery reported, in order.
    final class Updates: Sendable {
        private let seen = Mutex<[DiscoveredService]>([])

        init(_ discovery: DNSSDDiscovery) {
            let events = discovery.events
            Task { [weak self] in
                for await event in events {
                    if case .updated(let service) = event { self?.seen.withLock { $0.append(service) } }
                }
            }
        }

        var all: [DiscoveredService] { seen.withLock { $0 } }
    }

    static let add = DNSServiceFlags(kDNSServiceFlagsAdd)

    /// A discovery whose restarts and address queries keep their window for a minute, so that a
    /// test that is not about the window never sees it end, however loaded the machine is.
    static func discovery() -> DNSSDDiscovery {
        let d = DNSSDDiscovery(live: false)
        d.queue.sync { d.rediscoveryWindow = .seconds(60) }
        return d
    }

    /// The browse reports `name`.
    static func added(_ d: DNSSDDiscovery, _ name: String = name) {
        d.queue.sync { d.browseReply(flags: add, ifIndex: 1, err: 0, name: name) }
    }

    static func resolved(_ d: DNSSDDiscovery, _ name: String = name, host: String = "peer.local.",
                         port: UInt16 = 42000) {
        let txt = DNSSDDiscovery.encodeTXT(DNSSDDiscovery.realTXT(hostname: "peer", authPort: 42001,
                                                                 deviceKind: nil, alternate: false))
        d.queue.sync { d.resolveReply(name: name, err: 0, host: host, port: port, txt: txt) }
    }

    static func address(_ d: DNSSDDiscovery, _ ip: IPAddress, _ name: String = name) {
        d.queue.sync { d.addressReply(name: name, added: true, address: ip) }
    }

    /// A browse that has found `name` at `host` with both addresses.
    static func found(_ d: DNSSDDiscovery, _ name: String = name, host: String = "peer.local.",
                      addresses: [IPAddress] = [v4, v6]) {
        added(d, name)
        resolved(d, name, host: host)
        for ip in addresses { address(d, ip, name) }
    }

    static func queries(_ d: DNSSDDiscovery, _ host: String = "peer.local.", _ name: String = name) -> Int {
        d.queue.sync { d.startedForTest.count { $0 == "addr:\(name):\(host)" } }
    }

    /// Returns once every record reported so far has reached `updates`: the browse finds a device
    /// of its own, whose records come after them on the same stream.
    static func drained(_ d: DNSSDDiscovery, _ updates: Updates) async throws {
        let marker = "MARKER-\(UUID().uuidString)"
        found(d, marker, host: "marker.local.", addresses: [IPAddress("192.168.1.250")!])
        try await LoopbackTests.until("the marker's record", timeout: 5) {
            updates.all.contains { $0.ident.rawValue == marker && !$0.addresses.isEmpty }
        }
    }

    /// What `updates` got for the device (`id`) after its first `skip` records.
    static func records(_ updates: Updates, after skip: Int) -> [DiscoveredService] {
        Array(updates.all.filter { $0.ident == id }.dropFirst(skip))
    }

    @Test func restartKeepsAnsweringForKnownDevices() throws {
        let d = Self.discovery()
        d.startBrowsing()
        Self.found(d)
        #expect(d.current(Self.id)?.addresses == [Self.v4, Self.v6])
        d.restartBrowsing()
        d.queue.sync {}
        #expect(d.queue.sync { d.startedForTest.count { $0 == "browse" } } == 2)
        #expect(d.current(Self.id)?.addresses == [Self.v4, Self.v6])
        d.stopBrowsing()
        #expect(d.current(Self.id) == nil)
    }

    /// Reported again after a restart, a device keeps its addresses, whichever address
    /// mDNSResponder reports first, and a record that has not changed is not reported again. The
    /// session would take it for news: for a device whose address came from a registration or
    /// was typed in, the record's address is a move, which redials a device connecting or
    /// awaiting duplex and fails the offers waiting on its channel (`WarpSession.discovered`).
    @Test func aReaddedDeviceStartsFromItsAddresses() async throws {
        let d = Self.discovery()
        let updates = Updates(d)
        d.startBrowsing()
        Self.found(d)
        try await LoopbackTests.until("first records", timeout: 5) { updates.all.count == 3 }
        d.restartBrowsing()
        let queries = Self.queries(d)
        Self.added(d)
        #expect(Self.queries(d) == queries + 1, "no address query for the known target")
        Self.resolved(d)
        Self.address(d, Self.v6)
        Self.address(d, Self.v4)
        #expect(d.current(Self.id)?.addresses == [Self.v4, Self.v6])
        #expect(d.current(Self.id)?.preferredAddress == Self.v4)
        try await Self.drained(d, updates)
        #expect(Self.records(updates, after: 3).isEmpty, "an unchanged record was reported again")
    }

    /// What does change after a restart is reported as before: the record, a new address, an
    /// address the restarted query did not confirm. Repeats of the record are not.
    @Test func aChangeAfterARestartIsReported() async throws {
        let d = Self.discovery()
        let updates = Updates(d)
        d.startBrowsing()
        Self.found(d)
        try await LoopbackTests.until("first records", timeout: 5) { updates.all.count == 3 }
        d.restartBrowsing()
        Self.added(d)
        Self.resolved(d, port: 42010)
        Self.resolved(d, port: 42010)     // a second interface, say: the same record
        Self.address(d, Self.v4)
        Self.address(d, Self.v6)
        let other = IPAddress("192.168.1.9")!
        Self.address(d, other)
        try await Self.drained(d, updates)
        let after = Self.records(updates, after: 3)
        #expect(after.map(\.port) == [42010, 42010])
        #expect(after.map(\.addresses) == [[Self.v4, Self.v6], [Self.v4, Self.v6, other]])
    }

    /// The session forgot the device (`WarpSession.forget`): its next record is reported even
    /// unchanged, so that Refresh Devices brings back a device still on the network. Before the
    /// restart or while its record is carried.
    @Test(arguments: [true, false])
    func aForgottenDeviceIsReportedAgain(beforeTheRestart: Bool) async throws {
        let d = Self.discovery()
        let updates = Updates(d)
        d.startBrowsing()
        Self.found(d)
        try await LoopbackTests.until("first records", timeout: 5) { updates.all.count == 3 }
        if beforeTheRestart { d.reportAgain(Self.id) }
        d.restartBrowsing()
        if !beforeTheRestart { d.reportAgain(Self.id) }
        Self.added(d)
        Self.resolved(d)
        Self.resolved(d)
        try await Self.drained(d, updates)
        #expect(Self.records(updates, after: 3).map(\.addresses) == [[Self.v4, Self.v6]])
    }

    /// A session, not started, that takes `d` for its discovery.
    static func session(_ d: DNSSDDiscovery) async -> WarpSession {
        let config = WarpConfiguration(groupCode: "BrowseGroup", displayName: "Test", userName: "test",
                                       hostname: "test", downloadDirectory: FileManager.default.temporaryDirectory,
                                       useDiscovery: false)
        let session = WarpSession(configuration: config, store: EphemeralStateStore())
        await session.setDiscoveryForTest(d)
        return session
    }

    /// The session's `forget` asks for that, for a device it has a record of and for one it
    /// no longer knows.
    @Test(arguments: [true, false])
    func forgetAsksDiscoveryToReportTheDeviceAgain(known: Bool) async throws {
        let d = Self.discovery()
        let updates = Updates(d)
        d.startBrowsing()
        Self.found(d)
        try await LoopbackTests.until("first records", timeout: 5) { updates.all.count == 3 }
        let session = await Self.session(d)
        if known {
            // As the session's discovery task hands it over (`handleDiscovery`).
            await session.discovered(try #require(updates.all.last))
            #expect(await session.peers().map(\.id) == [Self.id])
        }
        #expect(await session.forget(Self.id))
        #expect(await session.peers().isEmpty)
        d.restartBrowsing()
        Self.added(d)
        Self.resolved(d)
        try await Self.drained(d, updates)
        #expect(Self.records(updates, after: 3).count == 1)
    }

    /// The session's other way of dropping a record asks for it as well: a flood of more than
    /// `maxUnconnectedPeers` registrations pushes out the oldest records of devices never online
    /// (`forgetUnconnectedPeers`), here one DNS-SD found that is still connecting. Its record does
    /// not change, so without that a restart reported nothing, and Refresh Devices never brought
    /// it back.
    @Test func aDeviceAFloodPushedOutComesBackOnRefresh() async throws {
        let d = Self.discovery()
        let updates = Updates(d)
        d.startBrowsing()
        Self.found(d)
        try await LoopbackTests.until("first records", timeout: 5) { updates.all.count == 3 }
        let session = await Self.session(d)
        await session.discovered(try #require(updates.all.last))
        #expect(await session.peers().first { $0.id == Self.id }?.state == .connecting)
        for i in 0..<WarpSession.maxUnconnectedPeers {
            var presence = WirePresence()
            presence.ident = "FLOOD\(i)-00000000000000000000"
            presence.hostname = "flood\(i)"
            presence.port = 9
            presence.authPort = 9
            presence.apiVersion = 2
            _ = await session.manualRegistration(presence, remote: "ipv4:127.0.0.1:50000")
        }
        #expect(await !session.peers().contains { $0.id == Self.id }, "the flood did not push it out")

        d.restartBrowsing()   // Refresh Devices (`refreshPeers`)
        Self.added(d)
        Self.resolved(d)
        try await Self.drained(d, updates)
        let again = Self.records(updates, after: 3)
        #expect(again.map(\.addresses) == [[Self.v4, Self.v6]], "the restart did not report it again")
        for record in again { await session.discovered(record) }
        #expect(await session.peers().contains { $0.id == Self.id }, "Refresh did not bring it back")
    }

    /// Reconnect (`refresh`) reports the record again, changed or not, as it always has; also
    /// after a restart.
    @Test func reconnectReportsTheRecordAgain() async throws {
        let d = Self.discovery()
        let updates = Updates(d)
        d.startBrowsing()
        Self.found(d)
        try await LoopbackTests.until("first records", timeout: 5) { updates.all.count == 3 }
        d.restartBrowsing()
        Self.added(d)
        Self.resolved(d)
        d.refresh(Self.id)
        d.queue.sync {}
        Self.resolved(d)
        try await Self.drained(d, updates)
        #expect(Self.records(updates, after: 3).map(\.addresses) == [[Self.v4, Self.v6]])
    }

    @Test func aNewTargetStartsAfresh() throws {
        let d = Self.discovery()
        d.startBrowsing()
        Self.found(d)
        d.restartBrowsing()
        Self.added(d)
        Self.resolved(d, host: "moved.local.")
        #expect(d.current(Self.id)?.addresses == [])
        #expect(Self.queries(d, "moved.local.") == 1)
        Self.address(d, IPAddress("192.168.1.77")!)
        #expect(d.current(Self.id)?.addresses == [IPAddress("192.168.1.77")!])
    }

    /// A restarted address query that does not report an address it started from within the
    /// window drops it: it went while no query ran.
    @Test func anAddressNotReportedAgainIsDropped() async throws {
        let d = DNSSDDiscovery(live: false)
        let updates = Updates(d)
        d.queue.sync { d.rediscoveryWindow = .milliseconds(300) }
        d.startBrowsing()
        Self.found(d)
        d.restartBrowsing()
        Self.added(d)
        Self.resolved(d)
        Self.address(d, Self.v6)
        try await LoopbackTests.until("the old address dropped", timeout: 5) {
            d.current(Self.id)?.addresses == [Self.v6]
        }
        try await LoopbackTests.until("the drop reported", timeout: 5) {
            updates.all.last { $0.ident == Self.id }?.addresses == [Self.v6]
        }
    }

    /// Reconnect re-resolves a device (`refresh`). Its address query was cancelled with the
    /// resolve and, with the same target, never started again: address changes went unseen.
    @Test func refreshKeepsFollowingAddresses() throws {
        let d = Self.discovery()
        d.startBrowsing()
        Self.found(d)
        let queries = Self.queries(d)
        d.refresh(Self.id)
        d.queue.sync {}
        Self.resolved(d)
        #expect(Self.queries(d) == queries + 1)
        #expect(d.current(Self.id)?.addresses == [Self.v4, Self.v6])
    }

    @Test func carriedRecordsExpire() async throws {
        let d = Self.discovery()
        let other = ConnectID(rawValue: "PEER-000000000000000000000002")
        d.startBrowsing()
        Self.found(d)
        Self.found(d, other.rawValue, host: "other.local.", addresses: [IPAddress("192.168.1.6")!])
        // Each restart takes the window as it is when it runs on the queue.
        d.queue.sync { d.rediscoveryWindow = .milliseconds(300) }
        d.restartBrowsing()
        Self.added(d, other.rawValue)     // back; the first one is not
        d.queue.sync { d.rediscoveryWindow = .seconds(60) }
        d.restartBrowsing()
        d.queue.sync {}
        // The first restart's record is kept, as well as what the second browse had.
        #expect(d.current(Self.id) != nil)
        #expect(d.current(other) != nil)
        // The first restart's window is over, the second's is not.
        try await Task.sleep(for: .seconds(1))
        #expect(d.current(Self.id) != nil, "the first restart's window ended the second's")
        d.queue.sync { d.rediscoveryWindow = .milliseconds(300) }
        d.restartBrowsing()
        try await LoopbackTests.until("both gone", timeout: 10) {
            d.current(Self.id) == nil && d.current(other) == nil
        }
    }
}
