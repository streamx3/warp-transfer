// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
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
