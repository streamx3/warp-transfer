// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// The write-ahead outbox shared by the share extension and the app.
///
/// ```
/// <root>/Outbox/                  excluded from backup
///   staging/<job>/                extension only, while preparing: job.json, items/, partial/, .alive
///   staging/<job>.interrupted/    the extension ran out of time; the next sweep removes it
///   sheet/<job>/                  held by the sheet while it sends the files itself (18.10 step 2);
///                                 from here it goes to ready/, by the sheet or by the app's takeover
///   sheet/.<job>-<uuid>.job.tmp   a job.json being written for sheet/<job> (`writeJob(_:in: .sheet)`)
///   takeover/<job>/               app only: taken from sheet/, rewritten here, then moved to ready/
///   ready/<job>/                  committed; the app owns it from here on (it may add `notice`)
///   sending/<job>/                app only, while this process holds the job's transfer
///   trash/<job>-<uuid>/           on its way out
/// ```
///
/// A job's state is the folder it is in, and every move between folders is one
/// `renamex_np(RENAME_EXCL)`: exactly one caller wins, and nothing is ever overwritten. Each path
/// has one writer, so there are no file locks; a lock held across a suspension gets an iOS
/// process killed (0xdead10cc). RENAME_EXCL is not emulated where a volume lacks it, because a
/// check-then-move would lose the one-winner guarantee; the group container is always APFS.
public struct Outbox: Sendable {
    public enum Folder: String, Sendable, CaseIterable {
        case staging, ready, sending, sheet
    }

    /// The folders that hold committed or held jobs. Staging is never listed as a job.
    public enum Queue: Sendable {
        case ready, sending, sheet

        var folder: Folder {
            switch self {
            case .ready: .ready
            case .sending: .sending
            case .sheet: .sheet
            }
        }
    }

    public struct Listing: Sendable {
        public var jobs: [OutboxJob]
        /// Job folders whose job.json is missing, corrupt, of another schema or for another id.
        public var unreadable: [Unreadable]
    }

    public struct Unreadable: Sendable, Equatable {
        public var folderName: String
        public var reason: String
    }

    public struct SweepReport: Sendable, Equatable {
        /// Jobs moved from sending/ back to ready/: the process that held them is gone.
        public var requeued: [UUID] = []
        /// Jobs removed from sending/ instead: already finished or declined, or half deleted.
        public var discarded: [UUID] = []
        /// Staging folders removed because they were interrupted or abandoned. If non-zero, the
        /// app says "A share was interrupted; share it again".
        public var interrupted = 0
    }

    public struct PendingSummary: Sendable, Equatable {
        public var count: Int
        public var bytes: UInt64
    }

    public static let jobFileName = "job.json"
    public static let itemsFolderName = "items"
    /// Copies in progress. An item appears in items/ only once its copy is complete.
    public static let partialFolderName = "partial"
    public static let aliveFileName = ".alive"
    /// `staging/<job>` becomes `staging/<job>.interrupted` when the extension runs out of time.
    public static let interruptedSuffix = ".interrupted"
    /// Put in ready/<job> or sending/<job> by the app once it has posted the job's "Ready to
    /// send" notification, so the extension does not post a second one.
    public static let noticeFileName = "notice"
    /// A staging folder whose heartbeat is older than this belongs to a dead extension.
    public static let staleStagingAge: TimeInterval = 60 * 60
    /// Space `hasRoom` leaves free, so a share never fills the phone.
    public static let spaceReserve: UInt64 = 100 << 20

    public let root: URL
    /// `<root>/Outbox`.
    public let directory: URL
    private var trash: URL { directory.appending(path: "trash", directoryHint: .isDirectory) }

    /// Creates the outbox folders if needed. `root` is `AppGroup.root()`, or a temporary
    /// directory in tests.
    public init(root: URL) throws {
        self.root = root
        directory = root.appending(path: "Outbox", directoryHint: .isDirectory)
        for folder in Folder.allCases {
            try FileManager.default.createDirectory(at: url(of: folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: takeoverDirectory, withIntermediateDirectories: true)
        // Shares can be gigabytes, and a restored backup could not send them anyway.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var outbox = directory
        try outbox.setResourceValues(values)
    }

    // MARK: Paths

    public func url(of folder: Folder) -> URL {
        directory.appending(path: folder.rawValue, directoryHint: .isDirectory)
    }

    public func jobURL(_ id: UUID, in folder: Folder) -> URL {
        url(of: folder).appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    /// The job's items. Each entry is one top-level item of the offer.
    public func itemsURL(_ id: UUID, in folder: Folder) -> URL {
        jobURL(id, in: folder).appending(path: Self.itemsFolderName, directoryHint: .isDirectory)
    }

    /// Where `markInterrupted` moves a staging job.
    public func interruptedURL(_ id: UUID) -> URL {
        url(of: .staging).appending(path: id.uuidString + Self.interruptedSuffix, directoryHint: .isDirectory)
    }

    private func partialURL(_ id: UUID) -> URL {
        jobURL(id, in: .staging).appending(path: Self.partialFolderName, directoryHint: .isDirectory)
    }

    // MARK: Staging (extension)

    /// Creates `staging/<id>/` with an empty items/ and a heartbeat. Fails if the folder exists.
    @discardableResult
    public func stage(_ id: UUID, now: Date = .now) throws -> URL {
        let folder = jobURL(id, in: .staging)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: itemsURL(id, in: .staging), withIntermediateDirectories: false)
        try heartbeat(id, at: now)
        return folder
    }

    /// Marks the staging folder as still being worked on. The launch sweep removes a folder whose
    /// heartbeat is older than `staleStagingAge`.
    public func heartbeat(_ id: UUID, at date: Date = .now) throws {
        let alive = jobURL(id, in: .staging).appending(path: Self.aliveFileName)
        try Data().write(to: alive)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: alive.path)
    }

    /// Records that the extension ran out of time: `staging/<id>` is renamed to
    /// `interruptedURL(id)`, so it can no longer be committed, and the next sweep removes it.
    ///
    /// It is a rename of the same folder `commit` renames, so when the expiry handler races a
    /// commit exactly one of them wins. Returns false if the job had already gone (committed or
    /// removed): then it was not interrupted.
    @discardableResult
    public func markInterrupted(_ id: UUID) throws -> Bool {
        try move(jobURL(id, in: .staging), to: interruptedURL(id))
    }

    /// Copies `source` into `staging/<id>/items/` and returns the name it was stored under.
    ///
    /// The name comes from `Naming.storedName` (the suggestion, or the source's own name, made
    /// safe; the source's extension is kept when the suggestion has none) and is unique within
    /// the job. A regular file is cloned where the volume can, which makes a same-volume copy
    /// nearly free; otherwise it is copied. A directory is copied recursively, with its files
    /// cloned the same way and symbolic links copied as links, never followed. A top-level
    /// symbolic link, or anything other than a file or a directory, is refused.
    ///
    /// The copy is made under partial/ and renamed into items/ only once it is complete, so an
    /// item in items/ is always whole and `commit` refuses a job while a copy is in progress.
    /// The stored copy loses the "locked" (immutable) and append-only flags, which would
    /// otherwise make the job impossible to delete.
    ///
    /// Add a job's items one at a time. Two calls at once could pick the same name; the second
    /// then fails with `alreadyExists` rather than overwrite.
    public func addItem(copying source: URL, suggestedName: String?, into id: UUID) throws -> String {
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            throw OutboxError.posix(operation: "lstat", path: source.path, code: errno)
        }
        let type = info.st_mode & S_IFMT
        // COPYFILE_CLONE clones when it can and copies when it cannot. It implies
        // COPYFILE_NOFOLLOW_SRC: links are copied as links.
        var flags = copyfile_flags_t(COPYFILE_CLONE)
        switch type {
        case S_IFREG: break
        case S_IFDIR: flags |= copyfile_flags_t(COPYFILE_RECURSIVE)
        default: throw OutboxError.unsupportedItem(source.path)
        }

        // Never created with intermediates: a staging folder that has gone stays gone.
        let partials = partialURL(id)
        if mkdir(partials.path, 0o755) != 0, errno != EEXIST {
            let code = errno
            if code == ENOENT { throw OutboxError.notFound(id) }
            throw OutboxError.posix(operation: "mkdir", path: partials.path, code: code)
        }
        // A fresh path: copyfile copies a folder *into* a destination folder that already exists.
        let partial = partials.appending(path: UUID().uuidString, directoryHint: .notDirectory)
        do {
            if copyfile(source.path, partial.path, nil, flags) != 0 {
                throw OutboxError.posix(operation: "copyfile", path: source.path, code: errno)
            }
            // The source can be swapped (for a link, say) between the lstat and the copy.
            var copied = stat()
            guard lstat(partial.path, &copied) == 0, copied.st_mode & S_IFMT == type else {
                throw OutboxError.unsupportedItem(source.path)
            }
            Self.makeRemovable(partial)
            let items = itemsURL(id, in: .staging)
            let taken = Set(try FileManager.default.contentsOfDirectory(atPath: items.path))
            let name = Naming.unique(Naming.storedName(suggested: suggestedName, sourceName: source.lastPathComponent),
                                     taken: taken)
            guard try move(partial, to: items.appending(path: name, directoryHint: .notDirectory)) else {
                throw OutboxError.notFound(id)
            }
            return name
        } catch {
            try? Self.removeTree(partial)
            throw error
        }
    }

    /// Whether the outbox's volume has room to copy `bytes`, keeping `reserve` spare.
    ///
    /// Pass the `source`: a source on the outbox's own volume is cloned, which costs almost no
    /// space, so then only the reserve is needed. (A clone that fails falls back to a full copy,
    /// which then fails with ENOSPC if it must.) Unknown capacity counts as room for the same
    /// reason.
    public func hasRoom(forBytes bytes: UInt64, copying source: URL? = nil,
                        keeping reserve: UInt64 = spaceReserve) -> Bool {
        let bytes = source.map(canClone) == true ? 0 : bytes
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        // A URL caches resource values; free space must be read fresh before every copy.
        var volume = directory
        volume.removeAllCachedResourceValues()
        guard let values = try? volume.resourceValues(forKeys: keys) else { return true }
        let available: UInt64
        if let important = values.volumeAvailableCapacityForImportantUsage {
            available = UInt64(max(important, 0))
        } else if let plain = values.volumeAvailableCapacity {
            available = UInt64(max(plain, 0))
        } else {
            return true
        }
        let (needed, overflow) = bytes.addingReportingOverflow(reserve)
        return !overflow && needed <= available
    }

    /// Whether `addItem` can clone `source`: it is on the outbox's volume, and that volume
    /// clones (APFS).
    public func canClone(_ source: URL) -> Bool {
        var from = stat()
        var to = stat()
        guard lstat(source.path, &from) == 0, stat(directory.path, &to) == 0, from.st_dev == to.st_dev else {
            return false
        }
        var volume = directory
        volume.removeAllCachedResourceValues()
        return (try? volume.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
    }

    // MARK: Jobs

    /// Writes job.json atomically into the job's folder in `folder`, which the caller must own:
    /// staging or sheet for the extension, ready or sending for the app. A folder that has gone
    /// is not created again.
    ///
    /// In sheet/ the write is strict (`writeSheetJob`): fsynced, and `movedAway` once the app has
    /// taken the job over.
    public func writeJob(_ job: OutboxJob, in folder: Folder) throws {
        if folder == .sheet { return try writeSheetJob(job) }
        try writeJob(job, at: jobURL(job.id, in: folder))
    }

    public func readJob(_ id: UUID, in folder: Folder) throws -> OutboxJob {
        try readJob(at: jobURL(id, in: folder))
    }

    /// job.json in the job folder `folder`, written atomically. The folder is not created.
    func writeJob(_ job: OutboxJob, at folder: URL) throws {
        try job.encoded().write(to: folder.appending(path: Self.jobFileName), options: .atomic)
    }

    func readJob(at folder: URL) throws -> OutboxJob {
        try OutboxJob.decoded(from: Data(contentsOf: folder.appending(path: Self.jobFileName)))
    }

    /// Moves `staging/<id>` to `ready/<id>` in one rename. Afterwards the extension only reads.
    ///
    /// Only a complete job is committed: its job.json must decode and name this id; a text must
    /// not be blank; files must be listed, once each, with sizes that add up, and each must be a
    /// file or a folder in items/ while no copy is in progress. Throws `interrupted` if
    /// `markInterrupted` got there first, and `notFound` if the folder has gone otherwise (the
    /// sheet was cancelled, or a sweep found it abandoned).
    public func commit(_ id: UUID) throws {
        try publish(id, to: .ready)
    }

    /// `commit`'s checks and its one rename from staging/, to `destination`. It races
    /// `markInterrupted` exactly as `commit` does.
    func publish(_ id: UUID, to destination: Folder) throws {
        let folder = jobURL(id, in: .staging)
        do {
            let job = try readJob(id, in: .staging)
            guard job.id == id else { throw OutboxError.incomplete(id, "job.json is for \(job.id)") }
            switch job.payload {
            case .text(let text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw OutboxError.incomplete(id, "the text is empty")
                }
            case .files(let files):
                try checkItems(files, of: id)
            }
        } catch {
            // A folder renamed away under the checks makes them fail; that is not the job's fault.
            if !exists(folder) { throw goneError(id) }
            if let error = error as? OutboxError { throw error }
            throw OutboxError.incomplete(id, "job.json: \(error)")
        }
        guard try move(folder, to: jobURL(id, in: destination)) else { throw goneError(id) }
    }

    private func checkItems(_ files: [OutboxJob.File], of id: UUID) throws {
        guard !files.isEmpty else { throw OutboxError.incomplete(id, "no items") }
        var total: UInt64 = 0
        var names = Set<String>()
        let items = itemsURL(id, in: .staging)
        for file in files {
            guard Self.isPlainName(file.name) else {
                throw OutboxError.incomplete(id, "bad item name \(file.name.debugDescription)")
            }
            // A receiver saves names that differ only in case or normalization as one.
            guard names.insert(Naming.comparisonKey(file.name)).inserted else {
                throw OutboxError.incomplete(id, "item \(file.name.debugDescription) is listed twice")
            }
            let (sum, overflow) = total.addingReportingOverflow(file.bytes)
            guard !overflow else { throw OutboxError.incomplete(id, "the item sizes overflow") }
            total = sum
            var info = stat()
            guard lstat(items.appending(path: file.name).path, &info) == 0 else {
                throw OutboxError.incomplete(id, "missing item \(file.name.debugDescription)")
            }
            // The app follows a top-level link when it sends; a link here was never copied by
            // addItem, so it is refused.
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR else {
                throw OutboxError.incomplete(id, "item \(file.name.debugDescription) is neither a file nor a folder")
            }
        }
        let copying = (try? FileManager.default.contentsOfDirectory(atPath: partialURL(id).path)) ?? []
        guard copying.isEmpty else { throw OutboxError.incomplete(id, "an item is still being copied") }
    }

    /// Why a staging job is not there.
    private func goneError(_ id: UUID) -> OutboxError {
        exists(interruptedURL(id)) ? .interrupted(id) : .notFound(id)
    }

    /// Takes a job for sending: `ready/<id>` to `sending/<id>`. Returns the job's folder in
    /// sending/, or nil if the job has already gone (claimed, removed). Throws on anything else.
    public func claim(_ id: UUID) throws -> URL? {
        let destination = jobURL(id, in: .sending)
        return try move(jobURL(id, in: .ready), to: destination) ? destination : nil
    }

    /// Gives a job back: `sending/<id>` to `ready/<id>`. Returns nil if it has gone.
    @discardableResult
    public func requeue(_ id: UUID) throws -> URL? {
        let destination = jobURL(id, in: .ready)
        return try move(jobURL(id, in: .sending), to: destination) ? destination : nil
    }

    /// Deletes a job from `folder`. The folder is first renamed into trash/, so a half-deleted
    /// job never shows in ready/ or sending/; whatever the delete leaves, the sweep empties.
    /// Returns false if the job was not there.
    @discardableResult
    public func remove(_ id: UUID, from folder: Folder) throws -> Bool {
        try discard(jobURL(id, in: folder), of: id)
    }

    /// Renames `folder` into trash/ and deletes it there. False if it was not there.
    func discard(_ folder: URL, of id: UUID) throws -> Bool {
        let trashed = trash.appending(path: "\(id.uuidString)-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard try move(folder, to: trashed) else { return false }
        try? Self.removeTree(trashed)
        return true
    }

    /// Records that the app posted the job's "Ready to send" notification (app only). The
    /// marker goes into the job's folder in ready/ or sending/; a job that has gone is not
    /// created again. Returns false if the job is in neither.
    @discardableResult
    public func markNoticed(_ id: UUID) throws -> Bool {
        for folder in [Folder.ready, .sending] {
            let marker = jobURL(id, in: folder).appending(path: Self.noticeFileName)
            let fd = open(marker.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
            if fd >= 0 {
                close(fd)
                return true
            }
            let code = errno
            guard code == ENOENT else { throw OutboxError.posix(operation: "open", path: marker.path, code: code) }
        }
        return false
    }

    /// Whether the app has posted the job's notification (read by the extension).
    public func isNoticed(_ id: UUID) -> Bool {
        [Folder.ready, .sending].contains { exists(jobURL(id, in: $0).appending(path: Self.noticeFileName)) }
    }

    /// The jobs in `queue`, oldest first. Folders that cannot be read are reported, not thrown,
    /// so one bad job cannot hide the others.
    public func jobs(in queue: Queue) -> Listing {
        jobs(at: url(of: queue.folder))
    }

    /// The jobs in the folder `parent`, as `jobs(in:)` lists them.
    func jobs(at parent: URL) -> Listing {
        var listing = Listing(jobs: [], unreadable: [])
        for (name, id) in jobFolders(at: parent) {
            do {
                let job = try readJob(at: parent.appending(path: name, directoryHint: .isDirectory))
                if job.id == id {
                    listing.jobs.append(job)
                } else {
                    listing.unreadable.append(Unreadable(folderName: name, reason: "job.json is for \(job.id)"))
                }
            } catch {
                listing.unreadable.append(Unreadable(folderName: name, reason: String(describing: error)))
            }
        }
        listing.jobs.sort { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        return listing
    }

    /// Count and total size of the jobs waiting in sheet/, takeover/, ready/ and sending/, for
    /// "2 shares (1.1 GB) waiting". Finished and declined jobs are not waiting.
    ///
    /// The other process may hand off, take over, claim or requeue a job while the folders are
    /// read. The folders are read in the order a job moves through them: sheet/, takeover/,
    /// ready/, sending/, then ready/ again for a job given back. Jobs are counted by id: a job
    /// moved once is counted once.
    public func pendingSummary() -> PendingSummary {
        pendingSummary(betweenPasses: {})
    }

    /// `betweenPasses` runs between the folder reads; tests move jobs there.
    func pendingSummary(betweenPasses: () -> Void) -> PendingSummary {
        var waiting: [UUID: UInt64] = [:]
        let folders = [url(of: .sheet), takeoverDirectory, url(of: .ready), url(of: .sending), url(of: .ready)]
        for (pass, folder) in folders.enumerated() {
            if pass > 0 { betweenPasses() }
            for job in jobs(at: folder).jobs where !job.lastKnownState.isFinal {
                waiting[job.id] = job.totalBytes
            }
        }
        let bytes = waiting.values.reduce(UInt64(0)) { total, bytes in
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            return overflow ? .max : sum
        }
        return PendingSummary(count: waiting.count, bytes: bytes)
    }

    /// Run once when the app's process starts, before it claims anything: `requeueOrphans`,
    /// then `removeAbandonedStaging` and `emptyTrash`.
    ///
    /// Best effort: anything that fails is left for the next launch.
    @discardableResult
    public func sweepAtLaunch(now: Date = .now) -> SweepReport {
        var report = requeueOrphans()
        report.interrupted = removeAbandonedStaging(now: now)
        emptyTrash()
        return report
    }

    /// At process start only: the transfers and grants that held the jobs in sending/ died with
    /// the old process. (Later, sending/ holds this process's own live jobs.)
    ///
    /// - A finished or declined job is removed; it was delivered, or refused, and only its
    ///   deletion was cut short. So is a folder without job.json, which only a delete leaves.
    /// - Every other job goes back to ready/, job.json untouched, and the re-offer rules apply.
    public func requeueOrphans() -> SweepReport {
        var report = SweepReport()
        for (_, id) in jobFolders(in: .sending) {
            let file = jobURL(id, in: .sending).appending(path: Self.jobFileName)
            let done = !exists(file) || (try? readJob(id, in: .sending))?.lastKnownState.isFinal == true
            if done {
                if (try? remove(id, from: .sending)) == true { report.discarded.append(id) }
            } else if (try? requeue(id)) != nil {
                report.requeued.append(id)
            }
        }
        return report
    }

    /// Removes staging folders the extension will not commit: interrupted ones, and those whose
    /// heartbeat is older than `staleStagingAge`. A fresh one is kept: on an iPad the extension
    /// may still be working while the app runs. Safe at any time. Returns how many it removed.
    @discardableResult
    public func removeAbandonedStaging(now: Date = .now) -> Int {
        var removed = 0
        for (name, id) in interruptedFolders() {
            if (try? discard(url(of: .staging).appending(path: name, directoryHint: .isDirectory), of: id)) == true {
                removed += 1
            }
        }
        for (_, id) in jobFolders(in: .staging) where isAbandoned(id, now: now) {
            if (try? remove(id, from: .staging)) == true { removed += 1 }
        }
        return removed
    }

    /// Deletes whatever earlier removals left in trash/. Safe at any time.
    public func emptyTrash() {
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []
        for name in leftovers {
            try? Self.removeTree(trash.appending(path: name))
        }
    }

    // MARK: Details

    func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func isAbandoned(_ id: UUID, now: Date) -> Bool {
        let folder = jobURL(id, in: .staging)
        // No heartbeat yet means the extension died between creating the folder and its first
        // heartbeat; the folder's own date stands in.
        let alive = folder.appending(path: Self.aliveFileName)
        let attributes = (try? FileManager.default.attributesOfItem(atPath: alive.path))
            ?? (try? FileManager.default.attributesOfItem(atPath: folder.path))
        guard let touched = attributes?[.modificationDate] as? Date else { return false }
        return now.timeIntervalSince(touched) > Self.staleStagingAge
    }

    /// The job folders in `folder`: directories named exactly as `jobURL` names them. Anything
    /// else is not ours.
    func jobFolders(in folder: Folder) -> [(name: String, id: UUID)] {
        jobFolders(at: url(of: folder))
    }

    func jobFolders(at parent: URL) -> [(name: String, id: UUID)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        return names.sorted().compactMap { name in
            guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
            var info = stat()
            guard lstat(parent.appending(path: name).path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                return nil
            }
            return (name, id)
        }
    }

    /// The folders `markInterrupted` left in staging/.
    private func interruptedFolders() -> [(name: String, id: UUID)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url(of: .staging).path)) ?? []
        return names.sorted().compactMap { name in
            guard name.hasSuffix(Self.interruptedSuffix) else { return nil }
            let stem = String(name.dropLast(Self.interruptedSuffix.count))
            guard let id = UUID(uuidString: stem), id.uuidString == stem else { return nil }
            return (name, id)
        }
    }

    func move(_ source: URL, to destination: URL) throws -> Bool {
        try renameExclusive(source, to: destination)
    }

    /// One path component that names something inside items/.
    private static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    /// Deletes a tree. If that fails, it makes the tree removable and tries once more: copied
    /// items keep their permissions, and trash from older builds may hold locked files.
    static func removeTree(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            makeRemovable(url)
            try FileManager.default.removeItem(at: url)
        }
    }

    /// The flags that stop even the owner from deleting a file: Finder's "Locked" (uchg) and
    /// append-only. Other user flags, such as UF_COMPRESSED, are part of the data.
    private static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// Clears the lock flags in a tree and gives the owner read access to its files and full
    /// access to its folders, so the owner can read and delete everything in it. Links are not
    /// followed. Best effort.
    static func makeRemovable(_ url: URL) {
        makeEntryRemovable(url.path)
        guard let walker = FileManager.default.enumerator(atPath: url.path) else { return }
        // The walker lists a folder before it reads it, so a folder fixed here can then be read.
        while let relative = walker.nextObject() as? String {
            makeEntryRemovable(url.appending(path: relative).path)
        }
    }

    private static func makeEntryRemovable(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        if info.st_flags & lockFlags != 0 {
            _ = lchflags(path, info.st_flags & ~lockFlags)
        }
        let owner: mode_t
        switch info.st_mode & S_IFMT {
        case S_IFDIR: owner = S_IRWXU
        case S_IFREG: owner = S_IRUSR
        default: return
        }
        if info.st_mode & owner != owner {
            _ = fchmodat(AT_FDCWD, path, (info.st_mode & 0o7777) | owner, AT_SYMLINK_NOFOLLOW)
        }
    }
}

/// One `renamex_np(RENAME_EXCL)`. Returns false if the source has gone.
///
/// The loser of a race between two identical moves can get EEXIST rather than ENOENT: the
/// winner's rename has already put the item at the destination. So EEXIST with the source gone
/// is "already gone" too; only EEXIST with the source still there is a real conflict.
func renameExclusive(_ source: URL, to destination: URL) throws -> Bool {
    if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
    let code = errno
    switch code {
    case ENOENT:
        return false
    case EEXIST:
        var info = stat()
        if lstat(source.path, &info) != 0, errno == ENOENT { return false }
        throw OutboxError.alreadyExists(destination.path)
    default:
        throw OutboxError.posix(operation: "rename", path: source.path, code: code)
    }
}

public enum OutboxError: Error, Equatable, CustomStringConvertible {
    /// job.json has a schema version this build does not know (nil: none at all).
    case unsupportedSchema(Int?)
    case alreadyExists(String)
    case notFound(UUID)
    case incomplete(UUID, String)
    case interrupted(UUID)
    /// A strict write into sheet/<id> found the folder gone: the app took the job over (or the
    /// sheet itself handed it off or removed it).
    case movedAway(UUID)
    case unsupportedItem(String)
    case posix(operation: String, path: String, code: Int32)

    public var description: String {
        switch self {
        case .unsupportedSchema(let v): "job.json has schema version \(v.map(String.init) ?? "none"), not 1"
        case .alreadyExists(let path): "\(path) already exists"
        case .notFound(let id): "job \(id) is not there"
        case .incomplete(let id, let why): "job \(id) is incomplete: \(why)"
        case .interrupted(let id): "job \(id) was interrupted"
        case .movedAway(let id): "job \(id) has left the sheet's folder"
        case .unsupportedItem(let path): "\(path) is neither a file nor a folder"
        case .posix(let op, let path, let code): "\(op) \(path): \(String(cString: strerror(code)))"
        }
    }
}
