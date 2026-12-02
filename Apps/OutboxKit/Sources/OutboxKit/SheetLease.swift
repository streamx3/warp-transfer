// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// The share sheet's claim on the app's two ports while it sends files itself (18.10 step 2,
/// "Coexistence with the app"). One writer, the sheet; the app reads it before every start of
/// its session and before it takes a sheet job over.
///
/// The ports are the real lock: both sessions bind the same two on 0.0.0.0, and a second bind
/// fails. The lease lets each side know about the other early, and tells the app how far the
/// sheet has got ("Finishing a share from the share sheet… 62%"). After the sheet releases it, a
/// `released` record stays, so the app can tell that a sheet ended recently (its 2 min rules).
///
/// Freshness is by the wall clock, stored to the second. A clock that jumps can at worst make a
/// live lease look stale early, which the app's takeover and the gate are built to survive.
public struct SheetLease: Sendable, Equatable {
    static let schemaVersion = 1

    /// How far the sheet has got. Shown by the app; a value from a newer build reads as `other`.
    public enum Stage: String, Codable, Sendable {
        case connecting, waiting, pulling, settling
        /// Given up by the sheet (`SheetLeaseFile.release`): never live, holds no job.
        case released
        case other

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Stage(rawValue: raw) ?? .other
        }
    }

    public var pid: Int32
    /// `currentBootID()` of the sheet, or "" if it could not be read.
    public var boot: String
    /// The share being sent. It names the holder: one sheet, one job.
    public var job: UUID
    public var stage: Stage
    public var bytes: UInt64
    public var total: UInt64
    /// Stored to the second; `init` rounds it down to match. For a released lease, when it was
    /// released.
    public var renewedAt: Date

    public init(job: UUID, stage: Stage = .connecting, bytes: UInt64 = 0, total: UInt64 = 0, renewedAt: Date,
                boot: String = currentBootID() ?? "", pid: Int32 = getpid()) {
        self.pid = pid
        self.boot = boot
        self.job = job
        self.stage = stage
        self.bytes = bytes
        self.total = total
        self.renewedAt = Date(timeIntervalSince1970: renewedAt.timeIntervalSince1970.rounded(.down))
    }

    /// Held by a running sheet: not released, the boot matches and `renewedAt` is less than
    /// `DirectFileLimits.leaseLive` (6 s) from `now`, either way. The sheet does not take over a
    /// live lease, and the app does not start its session while one exists.
    ///
    /// When either boot is unknown (nil or ""), time alone decides.
    public func isLive(now: Date, boot current: String?) -> Bool {
        stage != .released && bootMatches(current)
            && abs(now.timeIntervalSince(renewedAt)) < DirectFileLimits.leaseLive.timeInterval
    }

    /// Given up for the app's takeover: released, another boot, or not renewed for
    /// `DirectFileLimits.takeover` (30 s), either way.
    public func isAbandoned(now: Date, boot current: String?) -> Bool {
        stage == .released || !bootMatches(current)
            || abs(now.timeIntervalSince(renewedAt)) >= DirectFileLimits.takeover.timeInterval
    }

    /// Renewed, or released, less than `DirectFileLimits.recentLease` (2 min) from `now`, either
    /// way, by a sheet of this boot (when either boot is unknown, time alone decides). A live
    /// lease is recent. The app's 2-minute rules (18.10 step 2, P2 and P4): while a sheet holds
    /// the ports or has just let them go, a failed start of the app's session is retried, and
    /// the app keeps its stored ConnectID.
    public func isRecent(now: Date, boot current: String?) -> Bool {
        bootMatches(current) && abs(now.timeIntervalSince(renewedAt)) < DirectFileLimits.recentLease.timeInterval
    }

    /// The sheet's progress, 0...1, or nil before the total is known.
    public var progress: Double? {
        guard total > 0 else { return nil }
        return min(Double(bytes) / Double(total), 1)
    }

    /// `progress` once the receiver pulls (pulling, settling); nil before, when the bytes say
    /// nothing yet.
    public var pullProgress: Double? {
        stage == .pulling || stage == .settling ? progress : nil
    }

    /// How far the sheet has got with `job`, for the app's "Sending from the share sheet" card:
    /// nil unless this lease is live and names that job.
    public func progress(of job: UUID, now: Date, boot current: String?) -> SheetProgress? {
        guard self.job == job, isLive(now: now, boot: current) else { return nil }
        return SheetProgress(stage: stage, fraction: pullProgress)
    }

    /// The same sheet's lease: same job and pid.
    func isSameHolder(as other: SheetLease) -> Bool {
        job == other.job && pid == other.pid
    }

    private func bootMatches(_ current: String?) -> Bool {
        guard let current, !current.isEmpty, !boot.isEmpty else { return true }
        return current == boot
    }
}

/// A running sheet's stage with one job, as the app shows it.
public struct SheetProgress: Sendable, Equatable {
    public var stage: SheetLease.Stage
    /// 0...1 once the receiver pulls and the total is known; nil before.
    public var fraction: Double?

    public init(stage: SheetLease.Stage, fraction: Double?) {
        self.stage = stage
        self.fraction = fraction
    }
}

extension SheetLease: Codable {
    private enum CodingKeys: String, CodingKey { case v, pid, boot, job, stage, bytes, total, renewedAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .v)
        guard version == Self.schemaVersion else { throw OutboxError.unsupportedSchema(version) }
        pid = try c.decode(Int32.self, forKey: .pid)
        boot = try c.decode(String.self, forKey: .boot)
        job = try c.decode(UUID.self, forKey: .job)
        stage = try c.decode(Stage.self, forKey: .stage)
        bytes = try c.decode(UInt64.self, forKey: .bytes)
        total = try c.decode(UInt64.self, forKey: .total)
        renewedAt = try c.decode(Date.self, forKey: .renewedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .v)
        try c.encode(pid, forKey: .pid)
        try c.encode(boot, forKey: .boot)
        try c.encode(job, forKey: .job)
        try c.encode(stage, forKey: .stage)
        try c.encode(bytes, forKey: .bytes)
        try c.encode(total, forKey: .total)
        try c.encode(renewedAt, forKey: .renewedAt)
    }
}

/// `sheet-session.json`: the sheet acquires, renews and releases it; the app only reads it.
///
/// Every change is a rename, so a reader never sees half a file: acquire publishes with
/// `renamex_np(RENAME_EXCL)`, and renew and release swap with `RENAME_SWAP` and check what they
/// swapped out. No file locks: a lock held across a suspension gets an iOS process killed
/// (0xdead10cc).
///
/// Only an acquire over a lease that is not live moves the file aside for a moment, to check it
/// where no one else can change it. A reader that finds the file missing while such a check runs
/// looks again (`read`), and a renew retries, so a live holder is neither missed nor cut off.
public struct SheetLeaseFile: Sendable {
    public static let fileName = "sheet-session.json"

    public enum Acquisition: Sendable, Equatable {
        case acquired
        /// Another sheet holds a live lease (nil if it changed hands too often to say whose).
        case busy(SheetLease?)
    }

    public let url: URL
    private let directory: URL
    /// Waits between two looks at a file that may be missing only for a moment. Tests replace it.
    var pause: @Sendable () -> Void = { usleep(2_000) }
    /// Runs once an acquire has moved a lease aside, with the aside file; tests act there.
    var afterAside: @Sendable (URL) -> Void = { _ in }

    public init(root: URL) {
        directory = root
        url = root.appending(path: Self.fileName, directoryHint: .notDirectory)
    }

    /// nil for a missing, corrupt or newer file. Such a lease is not live for the sheet (it may
    /// acquire over it) and absent for the app (it may start its session and take jobs over). A
    /// file missing while a sheet checks it aside is looked at again, a few ms later.
    public func read() -> SheetLease? {
        for attempt in 0..<4 {
            if let data = try? Data(contentsOf: url) {
                return try? JSONFile.decoder().decode(SheetLease.self, from: data)
            }
            guard attempt < 3, hasAside() else { return nil }
            pause()
        }
        return nil
    }

    /// Whether a running sheet holds the lease. A missing, corrupt or released file is not live.
    public func isLive(now: Date = .now, boot: String? = currentBootID()) -> Bool {
        read()?.isLive(now: now, boot: boot) ?? false
    }

    /// Sheet only. Publishes `lease` unless another sheet holds a live one.
    ///
    /// A temporary file goes in with one RENAME_EXCL, so of two sheets acquiring at once exactly
    /// one wins. A lease that is not live (stale, another boot, released, corrupt) is first
    /// renamed aside and checked again there: if it turned live meanwhile, it is put back and the
    /// sheet is busy. `lease.boot` is the boot the others are judged by.
    public func acquire(_ lease: SheetLease, now: Date = .now) throws -> Acquisition {
        removeLeftovers()
        let temporary = try writeTemporary(lease)
        defer { _ = unlink(temporary.path) }
        for _ in 0..<3 {
            do {
                if try renameExclusive(temporary, to: url) { return .acquired }
                throw OutboxError.posix(operation: "rename", path: temporary.path, code: ENOENT)
            } catch OutboxError.alreadyExists {
                // Someone's lease is there; look at it below.
            }
            if let current = readNow() {
                if current.isSameHolder(as: lease), current.stage != .released { return .acquired }   // ours already
                if current.isLive(now: now, boot: lease.boot) { return .busy(current) }
            }
            _ = try removeIfNotLive(now: now, boot: lease.boot)
        }
        return .busy(read())
    }

    /// Sheet only. Replaces the lease with `lease` (same job and pid; new stage, progress and
    /// time) if it is still this sheet's. Returns false when it is not (another sheet took over a
    /// lease that had gone stale), when there is none, or when this sheet has released it: the
    /// sheet has lost it and must settle as on an expiry.
    public func renew(_ lease: SheetLease) throws -> Bool {
        try replaceOwn(lease, with: lease, evenIfReleased: false)
    }

    /// Sheet only. Replaces this sheet's lease (same job and pid) with a `released` record dated
    /// `now`: no longer live and holding no job, so the app may start its session and take over
    /// at once, yet it can still tell that a sheet ended recently. Returns false if the lease is
    /// not this sheet's.
    ///
    /// Another sheet's lease is put back at once if the swap took it, but one window remains: if
    /// this sheet's lease went stale (a freeze of 6 s or more) and another sheet acquires between
    /// the read and the swap, the released record stands in for that sheet's live lease until the
    /// swap back. A renew by that sheet just then returns false, and its share falls back to the
    /// app.
    @discardableResult
    public func release(_ lease: SheetLease, now: Date = .now) throws -> Bool {
        guard let current = read(), current.isSameHolder(as: lease) else { return false }
        let released = SheetLease(job: lease.job, stage: .released, bytes: lease.bytes, total: lease.total,
                                  renewedAt: now, boot: lease.boot, pid: lease.pid)
        return try replaceOwn(lease, with: released, evenIfReleased: true)
    }

    // MARK: Details

    /// One RENAME_SWAP of `replacement` with the lease, then a look at what came out: if it was
    /// not `own`'s (or `own`'s released record, unless `evenIfReleased`), it is swapped back. A
    /// lease missing for a moment (an acquirer checking it aside) is waited for a few ms.
    private func replaceOwn(_ own: SheetLease, with replacement: SheetLease, evenIfReleased: Bool) throws -> Bool {
        let temporary = try writeTemporary(replacement)
        defer { _ = unlink(temporary.path) }
        var swapped = false
        for attempt in 0..<4 {
            if try swap(temporary, url) {
                swapped = true
                break
            }
            if attempt < 3 { pause() }
        }
        guard swapped else { return false }
        let previous = (try? Data(contentsOf: temporary)).flatMap { try? JSONFile.decoder().decode(SheetLease.self, from: $0) }
        if let previous, previous.isSameHolder(as: own), evenIfReleased || previous.stage != .released {
            return true
        }
        // Not ours: put it back as it was. If the file is missing just then (moved aside by a sheet
        // checking it), it goes back with RENAME_EXCL instead.
        if try !swap(temporary, url) { _ = try? renameExclusive(temporary, to: url) }
        return false
    }

    /// The lease as it is now, without waiting out a check in progress.
    private func readNow() -> SheetLease? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONFile.decoder().decode(SheetLease.self, from: data)
    }

    /// Whether an acquire is checking a lease aside right now (or one was killed doing so).
    private func hasAside() -> Bool {
        let prefix = ".\(Self.fileName)."
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.contains { $0.hasPrefix(prefix) && $0.hasSuffix(".aside") }
    }

    /// Temporary and aside files older than an hour: left only by a sheet killed between two
    /// calls. Best effort. Judged by the real clock, as the files' dates are, never by the
    /// `now` an acquire was given: another sheet's file in use must never look old.
    private func removeLeftovers() {
        let now = Date.now
        let prefix = ".\(Self.fileName)."
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(prefix) && (name.hasSuffix(".tmp") || name.hasSuffix(".aside")) {
            let file = directory.appending(path: name, directoryHint: .notDirectory)
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > 60 * 60 else { continue }
            _ = unlink(file.path)
        }
    }

    /// Renames the lease aside, then decides on the copy aside, which no one else can change: it
    /// is deleted unless it is live. A live one (renewed since it was read) goes back; if a
    /// newcomer has taken the empty place meanwhile, the live one still wins (swapped in), and
    /// the newcomer finds out at its first renew.
    private func removeIfNotLive(now: Date, boot: String) throws -> Bool {
        let aside = directory.appending(path: ".\(Self.fileName).\(UUID().uuidString).aside", directoryHint: .notDirectory)
        guard try renameExclusive(url, to: aside) else { return false }
        afterAside(aside)
        let moved = (try? Data(contentsOf: aside)).flatMap { try? JSONFile.decoder().decode(SheetLease.self, from: $0) }
        guard let moved, moved.isLive(now: now, boot: boot) else {
            _ = unlink(aside.path)
            return true
        }
        for _ in 0..<3 {
            do {
                if try renameExclusive(aside, to: url) { return false }
            } catch OutboxError.alreadyExists {
                if renamex_np(aside.path, url.path, UInt32(RENAME_SWAP)) == 0 { break }
                // Gone again between the two calls: try the exclusive put-back once more.
            }
        }
        _ = unlink(aside.path)
        return false
    }

    /// The lease as a dot file beside the real one, never overwriting another.
    private func writeTemporary(_ lease: SheetLease) throws -> URL {
        let temporary = directory.appending(path: ".\(Self.fileName).\(UUID().uuidString).tmp", directoryHint: .notDirectory)
        try JSONFile.encoder().encode(lease).write(to: temporary, options: .withoutOverwriting)
        return temporary
    }

    /// One `renamex_np(RENAME_SWAP)`. False if either side is missing.
    private func swap(_ a: URL, _ b: URL) throws -> Bool {
        if renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw OutboxError.posix(operation: "rename (swap)", path: a.path, code: code)
    }
}
