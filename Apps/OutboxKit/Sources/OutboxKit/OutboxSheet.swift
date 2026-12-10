// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// sheet/: a job the share sheet sends by itself (18.10 step 2). The sheet moves its staged job
/// here before the offer (write-ahead), so whatever happens to the sheet the job survives, and
/// it leaves only towards ready/: by the sheet's `handOff`, or by the app's takeover once the
/// sheet is gone. Both start with a RENAME_EXCL of sheet/<id>, so exactly one of them wins.
///
/// The app's takeover goes through takeover/<id>, where job.json is read and rewritten before the
/// job enters ready/. A takeover cut short (the app killed, a write failed) stays there and the
/// next sweep finishes it, so ready/ never holds a job as the sheet last wrote it.
///
/// `sweepAtLaunch` and `requeueOrphans` never touch sheet/ or takeover/; `pendingSummary` counts
/// both.
extension Outbox {
    public struct SheetSweepReport: Sendable, Equatable {
        /// Still held by a sheet.
        public var kept: [UUID] = []
        /// Rewritten for the app and now in ready/.
        public var takenOver: [OutboxJob] = []
        /// Delivered, declined or cancelled: removed.
        public var removed: [UUID] = []
        /// Moved to ready/ as they were: job.json could not be read. Listed there as unreadable.
        public var unreadable: [UUID] = []
        /// Out of sheet/ but not yet in ready/: a write or move failed. The next sweep retries them.
        public var retry: [UUID] = []

        /// Whether the app sweeps again in `DirectFileLimits.sheetSweep` (10 s): a job is still
        /// in sheet/ (held by a sheet, or its move failed), or a takeover was cut short.
        ///
        /// - Parameter jobsInSheet: the job folders in sheet/ after this sweep, readable or not.
        public func wantsAnotherSweep(jobsInSheet: Int) -> Bool {
            jobsInSheet > 0 || !retry.isEmpty
        }
    }

    /// Where a job is, for the app (`place(of:)`).
    public enum JobPlace: Sendable, Equatable {
        /// Held by a sheet sending it itself.
        case sheet
        /// Being taken over by the app's sweep.
        case takeover
        case ready
        case sending
    }

    /// What became of a held job once the sheet settled it (`settleSheetJob`).
    public enum SheetJobEnd: Sendable, Equatable {
        /// Delivered, declined or cancelled, and removed.
        case removed
        /// In ready/, for the app.
        case handedOff
        /// The app took the job over first; its sweep settles it.
        case takenOver
        /// A write, the hand-off or the removal failed: the job stays in sheet/, and the app takes
        /// it over once the lease is released. Never handed off as the sheet last wrote it.
        case leftForTakeover
    }

    /// Sheet only: `staging/<id>` to `sheet/<id>`, with `commit`'s checks, after job.json was
    /// written in staging/ (state new). It races `markInterrupted` exactly as `commit` does:
    /// throws `interrupted` if the marker won, `notFound` if the folder has gone otherwise.
    public func hold(_ id: UUID) throws {
        try publish(id, to: .sheet)
    }

    /// Sheet only: `sheet/<id>` to `ready/<id>`, after writing job.json for the app. False if
    /// the folder has gone: the app took the job over first, and its takeover settles it.
    /// `settleSheetJob` calls this in the right order; prefer it.
    @discardableResult
    public func handOff(_ id: UUID) throws -> Bool {
        try move(jobURL(id, in: .sheet), to: jobURL(id, in: .ready))
    }

    /// Sheet only: `sheet/<id>` back to `staging/<id>`, for a share the sheet keeps while it is on
    /// screen (it tries again, or drops it) instead of handing it to the app. False if the folder
    /// has gone: the app took the job over first, and its takeover settles it.
    @discardableResult
    public func unhold(_ id: UUID) throws -> Bool {
        try move(jobURL(id, in: .sheet), to: jobURL(id, in: .staging))
    }

    /// Sheet only: settles the held job as `SheetPolicy.settlement` says, in the one safe order,
    /// and never throws. Every failure ends in a state the app's takeover handles, and a declined
    /// or cancelled job is never sent by it:
    /// - sent: the `SentFilesJournal` record first (true from `deliveryConfirmed` on, and what
    ///   settles a job the app takes over meanwhile), then job.json finished, then remove;
    /// - declined, cancelled: job.json in a final state first, so a takeover that wins the race
    ///   removes the job rather than sends it, then remove. If both fail (a full disk), job.json
    ///   is deleted, so the takeover lists the job as unreadable rather than sends it;
    /// - hand-off: job.json first, and the hand-off only if that write succeeded. If it failed,
    ///   the job stays for the app's takeover, which rewrites it.
    ///
    /// A job never held (still in staging/) is not for this: write it there and `commit` it.
    @discardableResult
    public func settleSheetJob(_ settlement: SheetSettlement, sentFiles: SentFilesJournal,
                               now: Date = .now) -> SheetJobEnd {
        switch settlement {
        case .sent(let job):
            // alreadyExists means recorded before; a full journal leaves job.json to settle it.
            if let record = SentFilesRecord(job: job, sentAt: now) { _ = try? sentFiles.record(record) }
            return finishSheetJob(job)
        case .declined(let job), .discard(let job):
            return finishSheetJob(job, neverSend: true)
        case .handOff(let job):
            do {
                try writeJob(job, in: .sheet)
            } catch OutboxError.movedAway {
                return .takenOver
            } catch {
                return .leftForTakeover
            }
            do {
                return try handOff(job.id) ? .handedOff : .takenOver
            } catch {
                return .leftForTakeover
            }
        }
    }

    /// Writes a final job.json, then removes the job. A failed write does not stop the removal.
    /// If both fail and the job must never be sent (`neverSend`), job.json is deleted: the
    /// takeover would otherwise read the state from before the settlement (waiting, under the
    /// offer's key) and send the job. The sheet still holds the lease here, so no takeover runs
    /// between the failures and the deletion.
    private func finishSheetJob(_ job: OutboxJob, neverSend: Bool = false) -> SheetJobEnd {
        var written = true
        do {
            try writeJob(job, in: .sheet)
        } catch OutboxError.movedAway {
            return .takenOver
        } catch {
            written = false   // The removal below still ends it.
        }
        do {
            return try remove(job.id, from: .sheet) ? .removed : .takenOver
        } catch {
            if neverSend, !written {
                _ = unlink(jobURL(job.id, in: .sheet).appending(path: Self.jobFileName).path)
            }
            return .leftForTakeover
        }
    }

    // MARK: Takeover (app)

    /// App only: takes over every job in sheet/ that no sheet holds any more (`SheetPolicy`),
    /// at launch, on foreground, on the signal, and every 10 s while sheet/ is not empty or the
    /// last report has jobs to retry.
    ///
    /// Each job not held is moved to takeover/<id> first; only then is job.json read, so a pull
    /// the sheet recorded before the move is never missed (the sheet's strict write fails once
    /// the folder has moved). It is rewritten there (`new` with no key if nothing was pulled,
    /// failed with `reachedTransfer` if anything may have been) and then moved to ready/, or it
    /// is removed if it was delivered, declined or cancelled. Takeovers cut short are finished
    /// first. Also removes job.json temporaries that a killed sheet left in sheet/ more than an
    /// hour ago. Best effort: anything that fails is left for the next sweep.
    ///
    /// sheet/ is listed before the lease is read: a sheet acquires the lease before it holds its
    /// job, so a live sheet's job is never listed without its lease being seen.
    ///
    /// - Parameters:
    ///   - leaseFile: sheet-session.json (a missing, corrupt or released one holds nothing).
    ///   - isSent: whether `SentFilesJournal` holds a record for a job; asked after the move.
    @discardableResult
    public func takeOverSheetJobs(leaseFile: SheetLeaseFile, isSent: (UUID) -> Bool, currentBoot: String?,
                                  now: Date = .now) -> SheetSweepReport {
        takeOverSheetJobs(leaseFile: leaseFile, isSent: isSent, currentBoot: currentBoot, now: now,
                          betweenReads: {}, beforeMove: { _ in })
    }

    /// `betweenReads` runs between the listing of sheet/ and the lease read, `beforeMove` before
    /// each job is moved; tests act there.
    func takeOverSheetJobs(leaseFile: SheetLeaseFile, isSent: (UUID) -> Bool, currentBoot: String?, now: Date,
                           betweenReads: () -> Void, beforeMove: (UUID) -> Void) -> SheetSweepReport {
        var report = SheetSweepReport()
        for (_, id) in jobFolders(at: takeoverDirectory) {
            finishTakeover(id, isSent: isSent, report: &report)
        }
        let listed = jobFolders(in: .sheet)
        betweenReads()
        let lease = listed.isEmpty ? nil : leaseFile.read()
        for (_, id) in listed {
            if SheetPolicy.isHeld(id, lease: lease, currentBoot: currentBoot, now: now) {
                report.kept.append(id)
                continue
            }
            beforeMove(id)
            guard (try? takeOver(id)) == true else { continue }
            finishTakeover(id, isSent: isSent, report: &report)
        }
        removeSheetTemporaries(olderThan: Self.staleStagingAge)
        return report
    }

    /// App only: `sheet/<id>` to `takeover/<id>`. False if the job has gone (the sheet handed it
    /// off or removed it). From here every write by the sheet fails (`movedAway`).
    func takeOver(_ id: UUID) throws -> Bool {
        try move(jobURL(id, in: .sheet), to: takeoverURL(id))
    }

    /// takeover/<id> to ready/<id>, rewritten by `SheetPolicy.takenOver`, or removed. On any
    /// failure it stays in takeover/ for the next sweep.
    private func finishTakeover(_ id: UUID, isSent: (UUID) -> Bool, report: inout SheetSweepReport) {
        let folder = takeoverURL(id)
        let job: OutboxJob
        do {
            job = try readJob(at: folder)
            guard job.id == id else { throw OutboxError.incomplete(id, "job.json is for \(job.id)") }
        } catch {
            guard exists(folder) else { return }
            // Nothing to rewrite: as it is, so the app lists it as unreadable.
            if (try? move(folder, to: jobURL(id, in: .ready))) == true {
                report.unreadable.append(id)
            } else {
                report.retry.append(id)
            }
            return
        }
        switch SheetPolicy.takenOver(job, sentRecord: isSent(id)) {
        case .discard:
            if (try? discard(folder, of: id)) == true { report.removed.append(id) } else { report.retry.append(id) }
        case .takeOver(let rewritten):
            do {
                // A sheet write already under way at the move can still land here; the sheet
                // counts it as failed, so this decision stands. Written up to 3 times until it
                // reads back: the sheet's writes are serialized, so at most one can land late.
                for _ in 0..<3 {
                    try writeJob(rewritten, at: folder)
                    if (try? readJob(at: folder)) == rewritten { break }
                }
                guard try move(folder, to: jobURL(id, in: .ready)) else { return }
                report.takenOver.append(rewritten)
            } catch {
                report.retry.append(id)
            }
        case .keep:
            break
        }
    }

    /// App only: where the job is now, or nil if it is in none of sheet/, takeover/, ready/ and
    /// sending/ (removed, or never there). The folders are looked at in the order a job moves
    /// through them, then ready/ once more for a job given back, so a job that moves meanwhile
    /// is found further on rather than missed.
    public func place(of id: UUID) -> JobPlace? {
        let places: [(JobPlace, URL)] = [
            (.sheet, jobURL(id, in: .sheet)), (.takeover, takeoverURL(id)), (.ready, jobURL(id, in: .ready)),
            (.sending, jobURL(id, in: .sending)), (.ready, jobURL(id, in: .ready)),
        ]
        return places.first { exists($0.1) }?.0
    }

    // MARK: Strict write (sheet only)

    /// job.json for `sheet/<id>`: written as a temporary file at the top of sheet/ (never inside
    /// the job's folder, so a move cannot carry a stray temporary into ready/), then renamed onto
    /// `sheet/<id>/job.json`. Throws `movedAway` if the folder has gone (taken over, handed off
    /// or removed), or if it may have moved while the rename ran; the temporary is deleted on
    /// every failure.
    ///
    /// The post-check: a rename resolves the folder before it commits, so it can land in the
    /// folder after the app has moved it and read job.json. Only the same folder still at
    /// sheet/<id> after the rename proves that the rename came before any move, and so that the
    /// app's read after its move sees it.
    ///
    /// Durable on return: the data is ordered before the rename (`F_BARRIERFSYNC`), and the
    /// folder is flushed after it (`F_FULLFSYNC`; plain `fsync` does not reach the flash on Apple
    /// platforms). A pull recorded here must survive a power loss, or the next boot could offer
    /// the job again by itself.
    func writeSheetJob(_ job: OutboxJob, afterRename: () -> Void = {}) throws {
        let data = try job.encoded()
        let folder = jobURL(job.id, in: .sheet)
        let folderFD = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folderFD >= 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { throw OutboxError.movedAway(job.id) }
            throw OutboxError.posix(operation: "open", path: folder.path, code: code)
        }
        defer { close(folderFD) }
        var held = stat()
        guard fstat(folderFD, &held) == 0 else {
            throw OutboxError.posix(operation: "fstat", path: folder.path, code: errno)
        }

        let temporary = url(of: .sheet)
            .appending(path: ".\(job.id.uuidString)-\(UUID().uuidString)\(Self.sheetTemporarySuffix)",
                       directoryHint: .notDirectory)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw OutboxError.posix(operation: "open", path: temporary.path, code: errno) }
        var renamed = false
        defer { if !renamed { _ = unlink(temporary.path) } }
        do {
            defer { close(fd) }
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw OutboxError.posix(operation: "write", path: temporary.path, code: errno)
                    }
                    offset += written
                }
            }
            if fcntl(fd, F_BARRIERFSYNC) != 0, fsync(fd) != 0 {
                throw OutboxError.posix(operation: "fsync", path: temporary.path, code: errno)
            }
        }
        let destination = folder.appending(path: Self.jobFileName)
        guard rename(temporary.path, destination.path) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { throw OutboxError.movedAway(job.id) }
            throw OutboxError.posix(operation: "rename", path: temporary.path, code: code)
        }
        renamed = true
        afterRename()
        var now = stat()
        guard lstat(folder.path, &now) == 0, now.st_dev == held.st_dev, now.st_ino == held.st_ino else {
            throw OutboxError.movedAway(job.id)
        }
        if fcntl(folderFD, F_FULLFSYNC) != 0, fsync(folderFD) != 0 {
            throw OutboxError.posix(operation: "fsync", path: folder.path, code: errno)
        }
    }

    static let sheetTemporarySuffix = ".job.tmp"

    // MARK: Details

    /// `<directory>/takeover`: jobs the app has moved out of sheet/ and not yet into ready/.
    var takeoverDirectory: URL {
        directory.appending(path: "takeover", directoryHint: .isDirectory)
    }

    func takeoverURL(_ id: UUID) -> URL {
        takeoverDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    /// Judged by the real clock, never the caller's `now`: modification dates come from it, and a
    /// `now` far ahead would delete a running sheet's temporary before its rename.
    private func removeSheetTemporaries(olderThan age: TimeInterval) {
        let now = Date.now
        let folder = url(of: .sheet)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(".") && name.hasSuffix(Self.sheetTemporarySuffix) {
            let file = folder.appending(path: name, directoryHint: .notDirectory)
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > age else { continue }
            _ = unlink(file.path)
        }
    }
}
