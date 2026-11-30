// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// Whether the app can act on a share right now, as last written by the app.
///
/// The app writes `reachableUntil` = now + 60 s while in the foreground and refreshes it every
/// 30 s; in the grace period after leaving, it is the end of the grace. So a frozen or killed app
/// stops counting as reachable on its own, without having to write "suspended" on the way out.
public struct Presence: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        case foreground, grace, suspended
    }

    public static let foregroundLease: TimeInterval = 60
    public static let refreshInterval: TimeInterval = 30

    public var phase: Phase
    public var reachableUntil: Date
    public var updatedAt: Date
    public var pid: Int32

    public init(phase: Phase, reachableUntil: Date, updatedAt: Date, pid: Int32 = getpid()) {
        self.phase = phase
        self.reachableUntil = reachableUntil
        self.updatedAt = updatedAt
        self.pid = pid
    }

    public static func foreground(now: Date = .now, pid: Int32 = getpid()) -> Presence {
        Presence(phase: .foreground, reachableUntil: now + foregroundLease, updatedAt: now, pid: pid)
    }

    public static func grace(until end: Date, now: Date = .now, pid: Int32 = getpid()) -> Presence {
        Presence(phase: .grace, reachableUntil: end, updatedAt: now, pid: pid)
    }

    public static func suspended(now: Date = .now, pid: Int32 = getpid()) -> Presence {
        Presence(phase: .suspended, reachableUntil: now, updatedAt: now, pid: pid)
    }

    public func isReachable(now: Date) -> Bool {
        phase != .suspended && now < reachableUntil
    }
}

/// `presence.json`: the app writes it on every phase change and each refresh; the extension
/// reads it.
public struct PresenceFile: Sendable {
    public static let fileName = "presence.json"

    public let url: URL

    public init(root: URL) {
        url = root.appending(path: Self.fileName, directoryHint: .notDirectory)
    }

    /// nil if the file is missing or cannot be read.
    public func read() -> Presence? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONFile.decoder().decode(Presence.self, from: data)
    }

    public func write(_ presence: Presence) throws {
        try JSONFile.encoder().encode(presence).write(to: url, options: .atomic)
    }

    /// A missing or corrupt file means not reachable.
    public func isReachable(now: Date = .now) -> Bool {
        read()?.isReachable(now: now) ?? false
    }
}
