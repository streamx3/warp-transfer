// SPDX-License-Identifier: MPL-2.0

import Foundation
#if os(macOS)
import IOKit
import IOKit.ps
#endif

/// What kind of machine a device is, as broadly as people name it: "MacBook", not "MacBook Pro
/// (14-inch, 2021)".
///
/// Our apps advertise it in the real DNS-SD TXT record as `device-type=<token>`. That key is this
/// port's addition, not upstream's; peers that do not know it ignore it, since they read TXT keys
/// by name only. The vocabulary is closed: a receiver accepts only these exact lowercase tokens
/// and ignores anything else, so a label or symbol always comes from this table and never from
/// the network. Our apps send only the Apple tokens; `linux`, `windows` and `android` are kept for
/// apps on those platforms.
public enum DeviceKind: String, Sendable, Hashable, CaseIterable {
    case macbook, imac, macmini, macstudio, macpro, mac
    case iphone, ipad
    case linux, windows, android

    /// The kind a TXT value names, or nil. Exact match only: "MacBook", " macbook" and
    /// "macbook-pro" are not tokens.
    public init?(token: String) {
        self.init(rawValue: token)
    }

    /// The token sent in the TXT record.
    public var token: String { rawValue }

    public var label: String {
        switch self {
        case .macbook: "MacBook"
        case .imac: "iMac"
        case .macmini: "Mac mini"
        case .macstudio: "Mac Studio"
        case .macpro: "Mac Pro"
        case .mac: "Mac"
        case .iphone: "iPhone"
        case .ipad: "iPad"
        case .linux: "Linux"
        case .windows: "Windows"
        case .android: "Android"
        }
    }

    /// The SF Symbol for the kind. The Apple product symbols (macbook, macmini, macstudio,
    /// macpro.gen3, iphone, ipad) may only refer to that Apple product, so `DeviceType.resolve`
    /// gives an Apple kind only when the device stated it. There is no "imac" symbol.
    public var symbolName: String {
        switch self {
        case .macbook: "macbook"
        case .imac: "desktopcomputer"
        case .macmini: "macmini"
        case .macstudio: "macstudio"
        case .macpro: "macpro.gen3"
        case .mac: "desktopcomputer"
        case .iphone: "iphone"
        case .ipad: "ipad"
        case .linux, .windows: "pc"
        case .android: "smartphone"
        }
    }

    public var isApple: Bool {
        switch self {
        case .macbook, .imac, .macmini, .macstudio, .macpro, .mac, .iphone, .ipad: true
        case .linux, .windows, .android: false
        }
    }

    /// This device's kind, worked out once. No network I/O. Nil where it cannot be told, and
    /// then nothing is advertised.
    public static let current: DeviceKind? = detect()

    private static func detect() -> DeviceKind? {
        #if os(macOS)
        return classifyMac(productName: registryProductName(), model: sysctlString("hw.model"),
                           hasInternalBattery: hasInternalBattery())
        #elseif os(iOS)
        var machine = ""
        #if targetEnvironment(simulator)
        // uname gives the Mac's architecture in the Simulator; the simulated model is here.
        machine = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        #endif
        if machine.isEmpty { machine = unameMachine() }
        return classifyApple(machine: machine)
        #else
        return nil
        #endif
    }

    /// A Mac's kind from what the system says about it, most specific first: the marketing name
    /// in the device tree ("MacBook Pro (14-inch, 2021)", Apple silicon), then the model
    /// identifier ("MacBookPro18,3"; newer machines say only "Mac14,3"), then whether it has a
    /// battery of its own. Anything else, a virtual machine say, is a plain Mac.
    static func classifyMac(productName: String?, model: String?, hasInternalBattery: Bool) -> DeviceKind {
        if let name = productName {
            let byName: [(String, DeviceKind)] = [
                ("MacBook", .macbook), ("iMac", .imac), ("Mac mini", .macmini),
                ("Mac Studio", .macstudio), ("Mac Pro", .macpro),
            ]
            if let hit = byName.first(where: { name.hasPrefix($0.0) }) { return hit.1 }
        }
        if let model {
            // "iMac" also covers "iMacPro1,1".
            let byModel: [(String, DeviceKind)] = [
                ("MacBook", .macbook), ("iMac", .imac), ("Macmini", .macmini), ("MacPro", .macpro),
            ]
            if let hit = byModel.first(where: { model.hasPrefix($0.0) }) { return hit.1 }
        }
        return hasInternalBattery ? .macbook : .mac
    }

    /// An iPhone's or iPad's kind from its model identifier ("iPhone17,1", "iPad13,4").
    static func classifyApple(machine: String) -> DeviceKind? {
        if machine.hasPrefix("iPhone") { return .iphone }
        if machine.hasPrefix("iPad") { return .ipad }
        return nil
    }

    #if os(macOS)
    /// "MacBook Pro (14-inch, 2021)". Present on Apple silicon; readable inside the App Sandbox.
    private static func registryProductName() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != MACH_PORT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        guard let value = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return nil }
        // NUL-terminated bytes.
        let name = String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
        return name.isEmpty ? nil : name
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    private static func hasInternalBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return false }
        return list.contains { source in
            let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
            return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }
    #endif

    #if os(iOS)
    private static func unameMachine() -> String {
        var info = utsname()
        guard uname(&info) == 0 else { return "" }
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
    #endif
}

/// A peer's kind and how we know it.
public struct DeviceType: Sendable, Hashable {
    public enum Basis: Sendable, Hashable {
        /// The device said so, in its TXT `device-type`.
        case stated
        /// Its SRV target is laid out the way python-zeroconf lays it out, as upstream Warpinator
        /// publishes it: the instance name itself rather than a host name.
        case announcement
        /// Its host name follows Windows' default pattern, "DESKTOP-" or "LAPTOP-" and 7 or 8
        /// letters and digits.
        case hostName
    }

    public var kind: DeviceKind
    public var basis: Basis

    public init(kind: DeviceKind, basis: Basis) {
        self.kind = kind
        self.basis = basis
    }

    /// "MacBook" when stated, "Probably Linux" when guessed.
    public var detail: String { basis == .stated ? kind.label : "Probably \(kind.label)" }

    /// Why a guessed kind was guessed; nil when the device stated it.
    public var reason: String? {
        switch basis {
        case .stated: nil
        case .announcement: "Guessed from how it announces itself on the network."
        case .hostName: "Guessed from its host name."
        }
    }

    /// The kind a peer states, else a guess from two specific signs, else nil: an honest blank
    /// beats a wrong label. Peers that state nothing are not taken to be Linux; third-party ports
    /// for Android and Windows state nothing either.
    ///
    /// Only a stated kind can be an Apple one, so the Apple product symbols are used only for
    /// devices that said they are that product.
    public static func resolve(stated: DeviceKind?, srvTarget: String?, hostname: String) -> DeviceType? {
        if let stated { return DeviceType(kind: stated, basis: .stated) }
        if DeviceNames.isZeroconfStyle(srvTarget) { return DeviceType(kind: .linux, basis: .announcement) }
        if isWindowsDefaultName(hostname) { return DeviceType(kind: .windows, basis: .hostName) }
        return nil
    }

    /// "DESKTOP-ABC1234", "LAPTOP-AB12CD34", any case.
    static func isWindowsDefaultName(_ hostname: String) -> Bool {
        let parts = hostname.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, ["DESKTOP", "LAPTOP"].contains(parts[0].uppercased()) else { return false }
        let rest = parts[1].utf8
        return (7...8).contains(rest.count)
            && rest.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }
    }
}

/// How a peer's names are shown: which host name to show, and the second line of a device row.
/// Pure functions, so the apps and the share extension show the same thing.
public enum DeviceNames {
    /// Host names that say nothing about the machine: what `HostName.current()` falls back to,
    /// and nothing at all. Compared trimmed and lowercased. OutboxKit's `PeerEntry` keeps a copy
    /// of this list; keep the two in step.
    public static let placeholderHosts: Set<String> = ["", "ios-device", "apple-device", "localhost"]

    public static func isPlaceholderHost(_ host: String) -> Bool {
        placeholderHosts.contains(host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Whether an SRV target is the instance name itself ("THINKBOOK-…._warpinator._tcp.local."),
    /// as python-zeroconf publishes it for upstream Warpinator. Bonjour peers give their host
    /// name there ("Andrews-iPhone.local.").
    public static func isZeroconfStyle(_ srvTarget: String?) -> Bool {
        guard var target = srvTarget?.lowercased() else { return false }
        if !target.hasSuffix(".") { target += "." }
        return target.hasSuffix("._warpinator._tcp.local.")
    }

    /// The host name a peer's SRV target gives ("Andrews-iPhone" for "Andrews-iPhone.local."),
    /// when it is a plain DNS label that says something: not the zeroconf layout, not the ident,
    /// not "localhost".
    public static func networkHost(srvTarget: String?, ident: String) -> String? {
        guard let target = srvTarget, target.utf8.count <= 255, !isZeroconfStyle(target) else { return nil }
        let label = target.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let bytes = label.utf8
        guard (1...63).contains(bytes.count),
              bytes.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0)
                                  || (0x61...0x7A).contains($0) || $0 == UInt8(ascii: "-") })
        else { return nil }
        if label.caseInsensitiveCompare(ident) == .orderedSame { return nil }
        if label.lowercased() == "localhost" { return nil }
        return label
    }

    /// The words of `s`, case and accents folded: "Andrews-iPhone" and "andrews iphone" have the
    /// same words, and so do "André" and "andre".
    public static func words(_ s: String) -> [String] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }

    public static func sameWords(_ a: String, _ b: String) -> Bool { words(a) == words(b) }

    /// "host · type", the second line of a device row. A part is left out when it only repeats
    /// the title, or the type the host: ("thinkbook", "thinkbook", "Linux") gives "Linux", and
    /// ("iPhone", "Andrews-iPhone", "iPhone") gives "Andrews-iPhone". May be "".
    ///
    /// A part is left out only when it is word for word the same. A host name that merely
    /// contains the type ("MacBook-Pro-2") does not hide it: host names are free text and say
    /// nothing reliable about the hardware.
    public static func machineLine(title: String, host: String?, type: String?) -> String {
        var parts: [String] = []
        if let host, !sameWords(host, title) { parts.append(host) }
        if let type, !sameWords(type, title), !(host.map { sameWords(type, $0) } ?? false) { parts.append(type) }
        return parts.joined(separator: " · ")
    }
}
