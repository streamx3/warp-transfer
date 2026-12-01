// SPDX-License-Identifier: MPL-2.0

import Foundation
#if os(macOS)
import SystemConfiguration
#endif

/// The stable per-installation identifier peers use as our DNS-SD instance name and as the
/// `ident` in every request: `UPPER(hostname)[:42] + "-" + 20 uppercase hex digits`.
///
/// Generate it once and persist it. Peers key all state on this exact string.
public struct ConnectID: Sendable, Hashable, CustomStringConvertible, Codable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static func generate(hostname: String) -> ConnectID {
        var random = [UInt8](repeating: 0, count: 10)
        for i in random.indices { random[i] = UInt8.random(in: 0...255) }
        let prefix = String(hostname.uppercased().prefix(42))
        let suffix = random.map { String(format: "%02X", $0) }.joined()
        return ConnectID(rawValue: "\(prefix)-\(suffix)")
    }

    /// Extracts the ident from a full DNS-SD service instance name, or returns the input
    /// when it is already a bare instance label.
    public static func fromInstanceName(_ name: String) -> ConnectID {
        if let range = name.range(of: "." + Discovery.serviceType) {
            return ConnectID(rawValue: String(name[..<range.lowerBound]))
        }
        return ConnectID(rawValue: name)
    }

    public var description: String { rawValue }
}

public enum Discovery {
    /// DNS-SD service type, without the domain.
    public static let serviceType = "_warpinator._tcp"
    public static let domain = "local."
}

public enum HostName {
    /// The short host name peers will display and that goes into the certificate CN.
    ///
    /// The iOS Simulator shares the Mac's kernel, so `gethostname` there gives the Mac's kernel
    /// name, which a DHCP server may have handed out ("DESKTOP-RSEBF7F"). It is named after the
    /// simulated device instead ("iPhone-15-Simulator").
    public static func current() -> String {
        #if os(iOS) && targetEnvironment(simulator)
        return simulatorName(environment: ProcessInfo.processInfo.environment)
        #else
        #if os(macOS)
        // The Bonjour name ("MacBook-Pro-2"), which is what the user set in Sharing settings.
        // The kernel host name can be whatever a DHCP server handed out.
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String?, !local.isEmpty {
            return sanitize(local)
        }
        #endif
        // gethostname, not ProcessInfo.hostName: the latter can block on a reverse lookup.
        var buffer = [CChar](repeating: 0, count: 256)
        let full = gethostname(&buffer, buffer.count) == 0
            ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        let short = full.split(separator: ".").first.map(String.init) ?? full
        if !short.isEmpty, short.lowercased() != "localhost" { return sanitize(short) }
        #if os(iOS)
        return "iOS-device"
        #else
        return "apple-device"
        #endif
        #endif
    }

    /// "iPhone-15-Simulator" for SIMULATOR_DEVICE_NAME "iPhone 15", else "iOS-Simulator".
    static func simulatorName(environment: [String: String]) -> String {
        let name = environment["SIMULATOR_DEVICE_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "iOS-Simulator" : sanitize(name + " Simulator")
    }

    /// Hostnames go into a TXT value and a certificate CN; keep them printable, short,
    /// and free of dots so the "first label" reading stays unambiguous.
    static func sanitize(_ name: String) -> String {
        let mapped = name.map { ch -> Character in
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" { return ch }
            return "-"
        }
        let collapsed = String(mapped).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return String(collapsed.prefix(63)).isEmpty ? "apple-device" : String(collapsed.prefix(63))
    }
}
