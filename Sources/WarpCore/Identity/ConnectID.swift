// SPDX-License-Identifier: MPL-2.0

import Foundation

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
    public static func current() -> String {
        // e.g. "Andriis-MacBook-Pro.local" -> "Andriis-MacBook-Pro"
        let full = ProcessInfo.processInfo.hostName
        let short = full.split(separator: ".").first.map(String.init) ?? full
        if !short.isEmpty, short.lowercased() != "localhost" { return sanitize(short) }
        #if os(iOS)
        return "iOS-device"
        #else
        return "apple-device"
        #endif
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
