// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpWire

/// Writes an incoming StartTransfer stream to disk, treating every frame as hostile.
///
/// Everything lands in a fresh hidden staging directory next to the destination and is moved
/// into place only when the stream ends cleanly, or, for the top-level items finished before
/// it, when it is cut (`abort()`). Existing files are never deleted because of
/// an offer: if a name is taken, the new item is saved under a unique name, or (when the user
/// chose overwrite) the old item is moved to the Trash where the platform has one. The one
/// exception is an item an earlier cut of the same sender kept (`replaceable`), still untouched:
/// the complete item that arrives again replaces it.
///
/// Checks applied (see the spec's receiver-hardening list):
/// - paths: relative, `/`-separated, no empty / `.` / `..` components, each component a legal
///   file name, first component exactly one of the offered top-level names; every separator
///   and dot decision is made on UTF-8 bytes, as the kernel makes it (see `PathRules`);
/// - every item's parent must be a directory this stream created, and the kernel enforces the
///   same: items are created relative to the staging directory with `O_NOFOLLOW_ANY`, so no
///   path this stream names is ever resolved through a symlink;
/// - kinds 1, 2, 3 only; each path at most once; at most the offered number of items;
/// - an offered size above `maxOfferedBytes` is refused; payload bytes capped at the offered
///   size; inflated chunks capped in size; what the stream takes of the volume, in whole
///   blocks and with every item's own cost, held to the `spaceBudget` the session reserved;
/// - symlinks are made only in `finish()`, after the last file is written, and are skipped
///   when their target is absolute or leaves their top-level item, judged both lexically and
///   by following the links that will really exist the way the kernel will (`ReceivedTree`);
///   once made, the kernel itself is asked where each one leads, and a link that leaves its
///   item fails the whole transfer (`linkStaysInside`);
/// - a file that holds an XSym link record is dropped (`XSymRecord`): FAT32, exFAT and SMB
///   volumes would read it as a link that none of the checks above has seen;
/// - what the writer remembers per item is bounded (`trackingBudget`), since an offer may
///   announce 0 bytes and millions of items;
/// - permission bits masked to 0o777, with the owner always able to read and write;
/// - nothing in the destination is replaced except by the user's overwrite choice: moves use
///   `RENAME_EXCL`, which also refuses a dangling symlink of the same name.
///
/// Names are not normalized here. Swift compares and hashes strings by canonical equivalence,
/// so every check above already treats the NFC and NFD spellings of a name as one name (a Mac
/// sender may use either), and Foundation's URLs pick the on-disk spelling themselves. The one
/// exception is following links in `ReceivedTree`, which matches names byte for byte and
/// treats anything looser as unknown.
final class IncomingWriter {
    struct Outcome {
        var savedItems: [URL]
        var warnings: [String]
        var itemsReceived: UInt64
    }

    enum Rejection: Error, Equatable, CustomStringConvertible {
        case badTopLevelName(String)
        case badPath(String)
        case notUnderOfferedItem(String)
        case unknownKind(Int32)
        case duplicatePath(String)
        case parentMissing(String)
        case tooManyItems(UInt64)
        case tooManyBytes(UInt64)
        case tooMuchSpace(UInt64)
        case implausibleSize(UInt64)
        case linkLeavesItem(String)
        case tooMuchToTrack(Int)
        case decompression(String)
        case io(String)
        /// The transfer was stopped while `finish()` ran, before anything was moved into place.
        case stopped

        var description: String {
            switch self {
            case .tooMuchToTrack(let n): "more items and names than can be kept track of (\(n >> 20) MiB)"
            case .badTopLevelName(let n): "offered name is not a valid file name: \(n.debugDescription)"
            case .badPath(let p): "invalid path \(p.debugDescription)"
            case .notUnderOfferedItem(let p): "\(p.debugDescription) is not inside an offered item"
            case .unknownKind(let k): "unknown item type \(k)"
            case .duplicatePath(let p): "\(p.debugDescription) was sent twice"
            case .parentMissing(let p): "\(p.debugDescription) arrived before its folder"
            case .tooManyItems(let n): "more items than the \(n) offered"
            case .tooManyBytes(let n): "more data than the \(n) bytes offered"
            case .tooMuchSpace(let n): "more disk space than the \(n) bytes set aside for the offer"
            case .implausibleSize(let n): "an offered size of \(n) bytes is not plausible"
            case .linkLeavesItem(let p): "the link \(p.debugDescription) leads outside the item it came with"
            case .decompression(let s): "compressed data is invalid: \(s)"
            case .io(let s): s
            case .stopped: "stopped"
            }
        }
    }

    static let maxInflatedChunk = 8 << 20
    /// Slack over the offered byte count, for files that grew slightly after the offer.
    static let byteSlack: UInt64 = 1 << 20
    /// The largest total an offer may announce (1 PiB). The total is the peer's to choose and
    /// feeds the free-space check and the byte budget; far above any real transfer, and far
    /// enough below `UInt64.max` that adding the slack or a free-space reserve cannot wrap.
    static let maxOfferedBytes: UInt64 = 1 << 50
    /// A directory entry and inode, erring high (`spacePerItem`). Measured per item with
    /// 250-byte names: about 1.2 KiB on APFS and HFS+, and on exFAT a 19-slot entry (608 bytes)
    /// for the item and another for its "._" file.
    static let itemOverhead: UInt64 = 2 << 10
    /// The "._" file in which a volume without native extended attributes keeps an item's: 4 KiB
    /// whatever the cluster size (measured on FAT16, FAT32 and exFAT with 512-byte clusters).
    static let appleDoubleSize: UInt64 = 4096
    /// What the writer may keep in memory about the items of one stream (`trackingCost`). The
    /// payload is capped by the offered size, but an offer may announce 0 bytes and up to
    /// `WarpSession.maxItemsPerOffer` items, and every item is remembered until the stream ends.
    /// This allows about 1.4 million files, or 130,000 to 340,000 folders depending on the
    /// length of their paths and names.
    static let maxTrackedBytes = 256 << 20

    let destination: URL
    let staging: URL
    private let stagingName: String
    private var destinationFD: Int32
    private var stagingFD: Int32
    private let topLevel: Set<String>
    private let topLevelOrder: [String]
    private let expectedCount: UInt64
    private let offeredBytes: UInt64
    private let byteBudget: UInt64
    /// How the destination volume allocates space (`FreeSpace.allocation`), and its unit.
    let allocation: Allocation
    var block: UInt64 { allocation.block }
    /// `spaceBudget` for this offer, and what the stream has taken of it so far (`charge`).
    let spaceBudget: UInt64
    private(set) var spaceUsed: UInt64 = 0
    private let decompress: Bool
    private let overwrite: Bool
    /// `ReceivedTree.resolutionBudget`; smaller only in tests.
    private let linkBudget: Int
    /// `maxTrackedBytes`; smaller only in tests.
    private let trackingBudget: Int
    /// The `trackingCost` of every item so far.
    private var tracked = 0

    private struct PendingLink {
        let path: String, parent: String, parentNode: Int, name: String, target: String
    }

    /// The file being written; its frames arrive back to back.
    private struct OpenFile {
        let path: String
        let handle: FileHandle
        let mode: UInt32
        let mtime: (UInt64, UInt32)
        /// Bytes written so far, and the first of them: enough to recognise an XSym record.
        var size: UInt64 = 0
        var head: [UInt8] = []

        mutating func wrote(_ data: Data) {
            size += UInt64(data.count)
            if head.count < XSymRecord.magic.count {
                head += data.prefix(XSymRecord.magic.count - head.count)
            }
        }
    }

    /// Every path sent so far (`PathKey`: a fixed-size key, whatever the path's length).
    private var seen: Set<PathKey> = []
    /// Every folder this stream created, by relative path; "" is the staging root.
    private var directoryNodes: [PathKey: Int] = [PathKey(""): ReceivedTree.root]
    private var tree = ReceivedTree()
    /// Offered top-level name -> the spelling its item was created under, for items that exist
    /// in the staging folder. A name whose frames created nothing (a top-level link, which is
    /// always skipped, or a file dropped as a link record) has no entry: on a volume that folds
    /// names, looking it up would find another item, and moving or removing that item through a
    /// spelling it was not created under corrupted exFAT volumes.
    private var arrivedAs: [String: String] = [:]
    private var pendingLinks: [PendingLink] = []
    private var deferredDirAttrs: [(path: String, mode: UInt32, mtime: (UInt64, UInt32))] = []
    private var current: OpenFile?
    private var currentPath: String?
    private(set) var itemsReceived: UInt64 = 0
    private(set) var bytesWritten: UInt64 = 0
    private var warnings: [String] = []
    private var skippedLinks = 0
    private var droppedLinkRecords = 0
    private var lastTopLevel: String?
    /// `finish()` has begun; `abort()` then keeps nothing unless the stop is what ended it.
    private var finishing = false
    /// `finish()` was ended by a stop (`Rejection.stopped`), with every link made and checked.
    private var stoppedInFinish = false
    /// Items are being moved into place; whatever happens next, nothing more is moved.
    private var moving = false
    /// Items an earlier cut transfer of the same sender kept here, by offered top-level name:
    /// an item that arrives again replaces its kept copy instead of being saved beside it.
    private let replaceable: [String: KeptItem]
    /// Every item moved into place so far, as `replaceable` takes it.
    private(set) var placed: [KeptItem] = []

    /// A top-level item moved into place, under `savedName` in `folder`; `inode` and `mtime`
    /// say whether the entry under that name is still that item, untouched since.
    struct KeptItem: Sendable, Equatable {
        let offeredName: String
        let folder: String
        let savedName: String
        let inode: Inode
        let mtime: Int

        /// Whether the entry `savedName` in the folder `dirFD` is still this item.
        func matches(in dirFD: Int32) -> Bool {
            guard let path = try? IncomingWriter.fsPath(savedName) else { return false }
            var st = stat()
            return fstatat(dirFD, path, &st, AT_SYMLINK_NOFOLLOW) == 0 && Self(offeredName, folder, savedName, st) == self
        }

        init(_ offeredName: String, _ folder: String, _ savedName: String, _ st: stat) {
            self.offeredName = offeredName
            self.folder = folder
            self.savedName = savedName
            inode = Inode(st)
            mtime = Int(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int(st.st_mtimespec.tv_nsec)
        }

        /// Whether it is still there, untouched (`matches`), looked up by path.
        var isStillThere: Bool {
            let dfd = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard dfd >= 0 else { return false }
            defer { close(dfd) }
            return matches(in: dfd)
        }
    }

    init(destination: URL, opKey: UInt64, topLevelNames: [String], expectedCount: UInt64,
         offeredBytes: UInt64, decompress: Bool, overwrite: Bool, replaceable: [KeptItem] = [],
         linkBudget: Int = ReceivedTree.resolutionBudget,
         trackingBudget: Int = IncomingWriter.maxTrackedBytes) throws(Rejection) {
        for name in topLevelNames where !PathRules.isValidComponent(name) {
            throw .badTopLevelName(name)
        }
        guard !topLevelNames.isEmpty else { throw .badTopLevelName("") }
        // The session refuses such offers already; this keeps the sum below from wrapping.
        guard offeredBytes <= Self.maxOfferedBytes else { throw .implausibleSize(offeredBytes) }
        self.destination = destination
        self.topLevel = Set(topLevelNames)
        self.topLevelOrder = topLevelNames
        self.expectedCount = expectedCount
        self.offeredBytes = offeredBytes
        self.byteBudget = offeredBytes + Self.byteSlack
        self.decompress = decompress
        self.overwrite = overwrite
        self.replaceable = Dictionary(replaceable.filter { $0.folder == destination.path }.map { ($0.offeredName, $0) },
                                      uniquingKeysWith: { _, last in last })
        self.linkBudget = linkBudget
        self.trackingBudget = trackingBudget
        let tag = String(UInt64.random(in: 0...UInt64.max), radix: 36)
        let stagingName = ".warptransfer-\(opKey)-\(tag).partial"
        self.stagingName = stagingName
        staging = destination.appendingPathComponent(stagingName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            throw .io("cannot create staging folder: \(error.localizedDescription)")
        }
        // The destination is the user's choice and may itself be reached through a link.
        // Everything below it is reached from these descriptors and never through one.
        let dfd = open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dfd >= 0 else { throw .io("cannot open \(destination.path): \(Self.lastError())") }
        guard mkdirat(dfd, stagingName, 0o700) == 0 else {
            let why = Self.lastError()
            close(dfd)
            throw .io("cannot create staging folder: \(why)")
        }
        let sfd = openat(dfd, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sfd >= 0 else {
            let why = Self.lastError()
            unlinkat(dfd, stagingName, AT_REMOVEDIR)
            close(dfd)
            throw .io("cannot open staging folder: \(why)")
        }
        destinationFD = dfd
        stagingFD = sfd
        allocation = FreeSpace.allocation(fd: sfd)
        spaceBudget = Self.spaceBudget(bytes: offeredBytes, items: expectedCount, allocation: allocation)
    }

    deinit { closeDescriptors() }

    /// Handles one frame. Returns the number of payload bytes written.
    @discardableResult
    func receive(_ piece: WirePiece) throws(Rejection) -> Int {
        if piece.path != currentPath {
            try closeCurrent()
            try begin(piece)
        }
        guard piece.kind == ItemKind.file.rawValue, var file = current, !piece.data.isEmpty else { return 0 }
        var data = piece.data
        if decompress {
            do {
                data = try Zlib.decompress(data, limit: Self.maxInflatedChunk)
            } catch {
                throw .decompression("\(error)")
            }
        }
        guard bytesWritten + UInt64(data.count) <= byteBudget else {
            throw .tooManyBytes(offeredBytes)
        }
        // Files take whole blocks: what this frame adds to the file's last one is charged too.
        let size = file.size + UInt64(data.count)
        try charge(Self.wholeBlocks(size, block) - Self.wholeBlocks(file.size, block))
        do {
            try file.handle.write(contentsOf: data)
        } catch {
            throw .io("write failed for \(file.path): \(error.localizedDescription)")
        }
        file.wrote(data)
        current = file
        bytesWritten += UInt64(data.count)
        return data.count
    }

    private func begin(_ piece: WirePiece) throws(Rejection) {
        let path = piece.path
        currentPath = path
        guard let kind = ItemKind(rawValue: piece.kind) else { throw .unknownKind(piece.kind) }
        let parts = try PathRules.components(of: path)
        guard topLevel.contains(parts[0]) else { throw .notUnderOfferedItem(path) }
        lastTopLevel = parts[0]
        let key = PathKey(path)
        guard !seen.contains(key) else { throw .duplicatePath(path) }
        let name = parts[parts.count - 1]
        tracked += Self.trackingCost(kind, path: path, name: name, target: piece.linkTarget)
        guard tracked <= trackingBudget else { throw .tooMuchToTrack(trackingBudget) }
        seen.insert(key)
        itemsReceived += 1
        guard itemsReceived <= expectedCount else { throw .tooManyItems(expectedCount) }

        let parent = parts.dropLast().joined(separator: "/")
        guard let parentNode = directoryNodes[PathKey(parent)] else { throw .parentMissing(path) }
        // The item's own cost (`spacePerItem`); a file's blocks are charged as its data arrives.
        try charge(Self.spacePerItem(allocation) - (kind == .file ? block : 0))
        let mtime = (piece.stamp.seconds, piece.stamp.micros)

        switch kind {
        case .directory:
            let parentFD = try openDirectory(parent)
            defer { close(parentFD) }
            let leaf = try Self.fsPath(name)
            guard mkdirat(parentFD, leaf, 0o700) == 0 else {
                throw .io("cannot create folder \(path): \(Self.lastError())")
            }
            if parts.count == 1 { arrivedAs[name] = name }
            directoryNodes[key] = tree.addDirectory(name, in: parentNode)
            deferredDirAttrs.append((path, piece.mode, mtime))
        case .symlink:
            // Recorded now, made in finish(): no frame of this stream is ever written while a
            // link it sent exists, and the link check sees the whole tree. A link skipped here
            // never exists, so it stays out of the tree: there its name must be as unknown as
            // on disk, where (on a case-insensitive volume) it may well find a sibling link
            // whose name differs only in case.
            guard PathRules.isContainedLink(target: piece.linkTarget, at: parts) else {
                skippedLinks += 1
                return
            }
            tree.addLink(name, target: piece.linkTarget, in: parentNode)
            pendingLinks.append(PendingLink(path: path, parent: parent, parentNode: parentNode,
                                            name: name, target: piece.linkTarget))
        case .file:
            let relative = try Self.fsPath(path)
            let fd = openat(stagingFD, relative, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw .io("cannot create \(path): \(Self.lastError())") }
            if parts.count == 1 { arrivedAs[name] = name }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            current = OpenFile(path: path, handle: handle, mode: piece.mode, mtime: mtime)
        }
    }

    private func closeCurrent() throws(Rejection) {
        guard let file = current else { return }
        current = nil
        if XSymRecord.matches(size: file.size, head: file.head) {
            // A link in disguise (see `XSymRecord`): drop it, as an escaping kind-3 link is.
            do { try file.handle.close() } catch { throw .io("close failed for \(file.path)") }
            let parts = try PathRules.components(of: file.path)
            let parentFD = try openDirectory(parts.dropLast().joined(separator: "/"))
            defer { close(parentFD) }
            // Kept, it would be saved: so a file that cannot be removed fails the transfer.
            guard unlinkat(parentFD, try Self.fsPath(parts[parts.count - 1]), 0) == 0 else {
                throw .io("cannot remove \(file.path): \(Self.lastError())")
            }
            if parts.count == 1 { arrivedAs[parts[0]] = nil }
            droppedLinkRecords += 1
            return
        }
        Self.applyAttributes(file.handle.fileDescriptor, mode: (file.mode & 0o777) | 0o600, mtime: file.mtime)
        do { try file.handle.close() } catch { throw .io("close failed for \(file.path)") }
    }

    /// Counts `n` more bytes of the volume as taken by this stream (`spaceUsed`).
    ///
    /// The payload and item caps already keep any stream within `spaceBudget`: a file's data
    /// rounds up by less than the block every item is allowed. This check states it where the
    /// space is taken, so that what the free-space check reserved holds whatever becomes of
    /// those caps.
    private func charge(_ n: UInt64) throws(Rejection) {
        let (sum, over) = spaceUsed.addingReportingOverflow(n)
        guard !over, sum <= spaceBudget else { throw .tooMuchSpace(spaceBudget) }
        spaceUsed = sum
    }

    /// `size` rounded up to whole `block`s, as a volume allocates it.
    static func wholeBlocks(_ size: UInt64, _ block: UInt64) -> UInt64 {
        (size / block + (size % block == 0 ? 0 : 1)) * block
    }

    /// What an item may take on disk beyond its data in whole blocks:
    /// - its own blocks: the unused end of a file's last one, a folder's own on FAT and exFAT,
    ///   or a link, which FAT and exFAT keep as a 1,067-byte file (`XSymRecord`): one block from
    ///   2 KiB up, three of 512 bytes;
    /// - on a volume without native extended attributes (`Allocation.sidecars`), the "._" file
    ///   that keeps the ones macOS gives every new file, folder and link (com.apple.provenance),
    ///   `appleDoubleSize` in whole blocks. APFS and HFS+ keep them in the item itself, and
    ///   charging them there too reserved twice what small files take (10 KiB an item against
    ///   about 5.3 KiB measured), so that trees that fit were held back from auto-accept;
    /// - and `itemOverhead` for its directory entries and inode.
    ///
    /// Measured per item with long names: 5.3 KiB for a one-byte file on APFS, 5.2 KiB on HFS+;
    /// with 512-byte clusters 5.7 KiB for a file and 6.7 KiB for a link on FAT32, 5.6 KiB for a
    /// file on exFAT; 65 KiB with exFAT's 32 KiB clusters.
    static func spacePerItem(_ a: Allocation) -> UInt64 {
        let own = max(a.block, wholeBlocks(XSymRecord.size, a.block))
        let sidecar = a.sidecars ? wholeBlocks(appleDoubleSize, a.block) : 0
        return own + sidecar + itemOverhead
    }

    /// The most a transfer of `items` items with `bytes` bytes of data may take on a volume
    /// that allocates space as `allocation` says, `byteSlack` included; `UInt64.max` when that
    /// does not fit. The session reserves this before accepting (`WarpSession.hasRoom`), and
    /// the writer counts what it writes against it: an offer may announce 0 bytes and a
    /// million one-byte files, each of which takes a block and more.
    static func spaceBudget(bytes: UInt64, items: UInt64, allocation: Allocation) -> UInt64 {
        let (perItem, o1) = items.multipliedReportingOverflow(by: spacePerItem(allocation))
        let (data, o2) = bytes.addingReportingOverflow(byteSlack)
        let (total, o3) = data.addingReportingOverflow(perItem)
        return o1 || o2 || o3 ? .max : total
    }

    /// Roughly what an item keeps in memory until the stream ends, erring high: every item its
    /// key in `seen`, and a folder or link an entry in `Made` while the links are checked (hash
    /// tables keep up to four times that around a resize: an empty file measured ~160 bytes
    /// when it also had an entry there); a folder also its path
    /// (its attributes are applied last), its `directoryNodes` entry, a tree node and its name
    /// twice (~2 KB measured for a 958-byte path); a link its path, folder, name and target in
    /// `pendingLinks`, and its name twice in the tree. Only folders and links keep anything
    /// that grows with the path: a file costs the same whatever its path.
    static func trackingCost(_ kind: ItemKind, path: String, name: String, target: String) -> Int {
        let item = 192
        switch kind {
        case .file: return item
        case .directory: return item + 512 + path.utf8.count + 2 * name.utf8.count
        case .symlink: return item + 512 + 2 * path.utf8.count + 2 * name.utf8.count + target.utf8.count
        }
    }

    /// The folder at `relative` (one this stream created), opened without following any link.
    private func openDirectory(_ relative: String) throws(Rejection) -> Int32 {
        let fd = relative.isEmpty
            ? openat(stagingFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            : openat(stagingFD, try Self.fsPath(relative), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw .io("cannot open folder \(relative): \(Self.lastError())") }
        return fd
    }

    private static func applyAttributes(_ fd: Int32, mode: UInt32, mtime: (UInt64, UInt32)) {
        _ = fchmod(fd, mode_t(mode))
        // Out-of-range stamps from the peer are ignored, not trapped on.
        guard mtime.0 > 0, let seconds = Int(exactly: mtime.0), mtime.1 < 1_000_000 else { return }
        let t = timespec(tv_sec: seconds, tv_nsec: Int(mtime.1) * 1000)
        _ = [t, t].withUnsafeBufferPointer { futimens(fd, $0.baseAddress) }
    }

    /// The stream ended without a transport error: move everything into place.
    ///
    /// `isStopped` is asked once more after the links are made, which can take a while (the
    /// peer chooses how many there are), and just before anything is moved: a stop that
    /// arrived meanwhile is honoured, and the caller aborts.
    func finish(isStopped: () -> Bool = { false }) throws(Rejection) -> Outcome {
        finishing = true
        try closeCurrent()
        try makeLinks()
        applyFolderAttributes()
        if isStopped() {
            stoppedInFinish = true
            throw .stopped
        }
        var discarded = false
        if itemsReceived < expectedCount, let last = lastTopLevel, let spelling = arrivedAs[last] {
            // The stream stopped early. The item in progress may be cut off, and the protocol
            // carries no sizes to tell, so drop it rather than save a damaged copy. If it cannot
            // be dropped, the transfer fails (and abort() tries again): saving it anyway once
            // kept a damaged copy under a warning that said it was discarded, and with overwrite
            // on, replaced the user's own item with it. `removeEntry` also reaches entries whose
            // absolute path is too long for `FileManager.removeItem`, which is how it failed.
            // An item that created nothing (no `arrivedAs` entry) has nothing to drop.
            guard Self.removeEntry(try Self.fsPath(spelling), in: stagingFD) else {
                throw .io("cannot discard the incomplete item \(last.debugDescription)")
            }
            arrivedAs[last] = nil
            discarded = true
        }
        var saved: [URL] = []
        try moveStagedItems(into: &saved)
        removeStaging()
        closeDescriptors()
        if itemsReceived < expectedCount {
            warnings.append("Received \(itemsReceived) of \(expectedCount) items; the sender stopped early"
                            + (discarded ? " and the incomplete item was discarded." : "."))
        }
        if skippedLinks > 0 {
            warnings.append("Skipped \(skippedLinks) link(s) pointing outside the transfer.")
        }
        if droppedLinkRecords > 0 {
            warnings.append("Skipped \(droppedLinkRecords) file(s) holding a link record that FAT, exFAT and SMB disks would follow.")
        }
        return Outcome(savedItems: saved, warnings: warnings, itemsReceived: itemsReceived)
    }

    /// Children before parents, so a read-only folder does not block fixing its contents.
    private func applyFolderAttributes() {
        for entry in deferredDirAttrs.reversed() {
            guard let relative = try? Self.fsPath(entry.path) else { continue }
            let fd = openat(stagingFD, relative, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            Self.applyAttributes(fd, mode: (entry.mode & 0o777) | 0o700, mtime: entry.mtime)
            close(fd)
        }
    }

    /// Moves every staged top-level item into place, in offered order, by the naming and
    /// overwrite rules below, adding each to `saved` as it lands.
    private func moveStagedItems(into saved: inout [URL]) throws(Rejection) {
        moving = true
        let fm = FileManager.default
        // What the destination held before anything was moved in, for replacing an item only by
        // its own spelling (`existingSpelling`). Read only when something would be replaced.
        let before = overwrite && topLevelOrder.contains { arrivedAs[$0] != nil && Self.entryExists(destinationFD, $0) }
            ? Self.entriesByInode(destinationFD) : [:]
        // A base URL must end in "/" for a relative path to resolve inside it: without one, the
        // last component of `destination` is replaced, and the folder beside it is addressed.
        let folder = URL(fileURLWithPath: destination.path, isDirectory: true)
        for name in topLevelOrder {
            // Only by the spelling the item was created under (see `arrivedAs`).
            guard let spelling = arrivedAs[name], let source = try? Self.fsPath(spelling) else { continue }
            var st = stat()
            guard fstatat(stagingFD, source, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if let kept = replaceable[name], kept.matches(in: destinationFD), let path = try? Self.fsPath(kept.savedName) {
                // The copy an earlier cut of this sender kept, untouched since: this one replaces
                // it, as upstream removes a resent item before receiving it (src/transfers.py:189-193).
                _ = Self.removeEntry(path, in: destinationFD)
            }
            if overwrite, let existing = Self.existingSpelling(of: name, in: destinationFD, among: before) {
                let target = existing.withUnsafeBufferPointer {
                    URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: folder)
                }
                // Never anything but an entry of the download folder itself.
                guard target.absoluteURL.deletingLastPathComponent().standardizedFileURL.path
                        == folder.absoluteURL.standardizedFileURL.path else {
                    throw .io("cannot replace \(name): it resolves outside \(destination.path)")
                }
                #if os(macOS)
                if (try? fm.trashItem(at: target, resultingItemURL: nil)) == nil {
                    try? fm.removeItem(at: target)
                }
                #else
                try? fm.removeItem(at: target)
                #endif
            }
            let savedName = try moveIntoPlace(source, as: name)
            saved.append(destination.appendingPathComponent(savedName))
            if let path = try? Self.fsPath(savedName), fstatat(destinationFD, path, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                placed.append(KeptItem(name, destination.path, savedName, st))
            }
        }
    }

    /// Creates the links that stay inside their item, now that the whole tree is known.
    private func makeLinks() throws(Rejection) {
        // Judge the links against a tree that holds exactly the links that will exist. Skipping
        // one makes its name unknown, which can change the verdict on links judged before it
        // (one may have been judged by following it), so judge again until a pass skips none.
        // A pass is repeated only after it dropped a link, so this ends; every pass spends the
        // one budget, and a link judged after it has run out is skipped.
        var budget = linkBudget
        var links = pendingLinks
        while true {
            var kept: [PendingLink] = []
            for link in links {
                if tree.staysInside(target: link.target, from: link.parentNode, budget: &budget) {
                    kept.append(link)
                } else {
                    tree.removeLink(link.name, in: link.parentNode)
                    skippedLinks += 1
                }
            }
            if kept.count == links.count { break }
            links = kept
        }
        for link in links {
            let parentFD = try openDirectory(link.parent)
            defer { close(parentFD) }
            let target = try Self.fsPath(link.target), leaf = try Self.fsPath(link.name)
            // A failure here must stop the transfer: other links may have been judged by
            // following this one.
            guard symlinkat(target, parentFD, leaf) == 0 else {
                throw .io("cannot create link \(link.path): \(Self.lastError())")
            }
        }
        // Defence in depth: with every link in place, ask the kernel where each one leads. The
        // tree should already have made this impossible; if the volume resolves names in a way
        // it did not foresee, the transfer fails and abort() removes everything.
        guard !links.isEmpty else { return }
        let made = try madeNow(links)
        for link in links {
            let parentFD = try openDirectory(link.parent)
            defer { close(parentFD) }
            guard Self.linkStaysInside(parentFD: parentFD, leaf: try Self.fsPath(link.name), target: link.target,
                                       item: tree.topLevel(of: link.parentNode), made: made) else {
                throw .linkLeavesItem(link.path)
            }
        }
    }

    /// The folders and links of this stream, as the kernel check of the links knows them (see
    /// `linkStaysInside`): each by the identity the volume gives it now, with the top-level
    /// item it is in (`ReceivedTree.topLevel(of:)`).
    struct Made {
        var folders: [Inode: Int] = [:]
        var links: [Inode: Int] = [:]
    }

    /// `Made` for the items `links` are in, measured now: after the last link was made, and
    /// right before they are checked. Each entry is reached through the spelling it was created
    /// under, from its own folder (opened without following any link, as when it was made), so
    /// no path is longer here than it was then.
    private func madeNow(_ links: [PendingLink]) throws(Rejection) -> Made {
        var made = Made()
        let items = Set(links.map { tree.topLevel(of: $0.parentNode) })
        func measure(_ path: String, kind: mode_t) throws(Rejection) -> Inode {
            let parts = try PathRules.components(of: path)
            let parentFD = try openDirectory(parts.dropLast().joined(separator: "/"))
            defer { close(parentFD) }
            var st = stat()
            guard fstatat(parentFD, try Self.fsPath(parts[parts.count - 1]), &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw .io("cannot read \(path): \(Self.lastError())")
            }
            guard st.st_mode & S_IFMT == kind else { throw .io("\(path) changed while it was received") }
            return Inode(st)
        }
        for entry in deferredDirAttrs {
            guard let node = directoryNodes[PathKey(entry.path)], items.contains(tree.topLevel(of: node)) else { continue }
            made.folders[try measure(entry.path, kind: S_IFDIR)] = tree.topLevel(of: node)
        }
        for link in links {
            made.links[try measure(link.path, kind: S_IFLNK)] = tree.topLevel(of: link.parentNode)
        }
        return made
    }

    /// Whether the existing link `leaf` in `parentFD` leads, by the kernel's own resolution,
    /// to somewhere inside `item`.
    ///
    /// Nothing is opened: `fstatat` only looks. A link that resolves to a folder must land on
    /// one of `made.folders` in `item`. One that resolves to anything else is judged by where
    /// the kernel found it: the folder that holds it must be one of `made.folders` in `item`, and
    /// the entry there must be the thing itself, or one of `made.links`, each of which passes
    /// this same check, so a chain of links ends inside too. One that dangles (or loops) must at
    /// least start inside: the longest part of its target that does resolve must be inside
    /// `item` by the same rules, and the rest must not hold a `..`, so that whatever might
    /// appear there later is still below `item`.
    ///
    /// Why a file is never recognised by its number. FAT32 and exFAT have no inodes. macOS
    /// numbers a file there by its first cluster, which it gets only when data is first written,
    /// and a file without clusters (an empty one) by a counter that moves whenever its directory
    /// entry is rewritten (chmod, utimes) or its vnode is recycled. So the number a file had when
    /// it was created never matched where a link to it leads, and no number noted while the
    /// stream ran can be trusted at the end either: an empty file's moves at any time, and a
    /// cluster freed by a removed file may go to the next file at once, as FAT32 does (all
    /// measured on macOS 27).
    ///
    /// Why the numbers of `made` are safe to compare. A folder and a link keep theirs for as
    /// long as they exist: on APFS and HFS+ it is their inode; on FAT32 and exFAT it is their
    /// first cluster, which a folder owns from the moment it is made, and a link too, which
    /// those volumes keep as a 1,067-byte file (`XSymRecord`). `made` is measured after every
    /// link exists and right before the check (`madeNow`), and nothing in the staging folder
    /// changes in between. So each number in it belongs, while the check runs, to a folder or
    /// link of `item` that exists, and no other entry of the volume can have that number then:
    /// a cluster has one owner, and an inode one file.
    static func linkStaysInside(parentFD: Int32, leaf: [CChar], target: String, item: Int, made: Made) -> Bool {
        let parts = PathRules.linkComponents(target)
        func path(_ count: Int) -> [CChar]? {
            try? fsPath(count == 0 ? "." : parts[..<count].joined(separator: "/"))
        }
        /// What the first `count` components of the target lead to, following links.
        func resolved(_ count: Int) -> stat? {
            var st = stat()
            guard let p = path(count), fstatat(parentFD, p, &st, 0) == 0 else { return nil }
            return st
        }
        /// Whether `st`, what the first `count` components lead to, is inside `item`.
        func isInside(_ count: Int, _ st: stat) -> Bool {
            if st.st_mode & S_IFMT == S_IFDIR { return made.folders[Inode(st)] == item }
            // Not a folder, so the last component is a name (`.` and `..` lead to folders),
            // looked up in the folder the components before it lead to.
            guard count > 0, !PathRules.isDot(parts[count - 1]), !PathRules.isDotDot(parts[count - 1]),
                  let holder = resolved(count - 1), holder.st_mode & S_IFMT == S_IFDIR,
                  made.folders[Inode(holder)] == item, let p = path(count) else { return false }
            var entry = stat()
            guard fstatat(parentFD, p, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
            return entry.st_mode & S_IFMT != S_IFLNK || made.links[Inode(entry)] == item
        }
        var st = stat()
        if fstatat(parentFD, leaf, &st, 0) == 0 { return isInside(parts.count, st) }
        // The kernel resolves a path one component at a time, so if a prefix resolves, every
        // shorter one does: binary search for the longest. The empty prefix is the link's own
        // folder; `parts.count + 1` stands for "past the end".
        var low = 0, high = parts.count + 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if resolved(middle) != nil { low = middle } else { high = middle }
        }
        guard let deepest = resolved(low), isInside(low, deepest) else { return false }
        return !parts[low...].contains(where: PathRules.isDotDot)
    }

    /// Moves a staged top-level item to `name` in the destination, or to the first free
    /// "name (n)", never replacing whatever is there. Returns the name used.
    private func moveIntoPlace(_ source: [CChar], as name: String) throws(Rejection) -> String {
        var candidate = name
        for attempt in 1...10_000 {
            let target = try Self.fsPath(candidate)
            var code: Int32 = 0
            if renameatx_np(stagingFD, source, destinationFD, target, UInt32(RENAME_EXCL)) != 0 {
                code = errno
                if code == ENOTSUP || code == EINVAL {
                    // File systems without RENAME_EXCL: check, then move.
                    code = Self.entryExists(destinationFD, candidate) ? EEXIST
                        : renameat(stagingFD, source, destinationFD, target) == 0 ? 0 : errno
                }
            }
            if code == 0 { return candidate }
            guard code == EEXIST else {
                throw .io("cannot move \(name) into place: \(String(cString: strerror(code)))")
            }
            candidate = PathRules.uniqueName(for: name, attempt: attempt)
        }
        throw .io("cannot move \(name) into place: no free name")
    }

    /// Whether anything, a dangling symlink included, has this name in the folder `dirFD`.
    private static func entryExists(_ dirFD: Int32, _ name: String) -> Bool {
        guard let path = try? fsPath(name) else { return false }
        var st = stat()
        return fstatat(dirFD, path, &st, AT_SYMLINK_NOFOLLOW) == 0
    }

    /// The exact spelling, as the volume keeps it, of the entry `name` finds in the folder
    /// `dirFD`, if that entry is one of `entries` (`entriesByInode`, read before anything was
    /// moved in); nil otherwise.
    ///
    /// On a volume that folds names, `name` finds an entry spelled otherwise: "k" finds the
    /// Kelvin sign's "K", "ａ" the fullwidth "Ａ". Moving that entry to the Trash through the
    /// offered spelling left exFAT volumes inconsistent (fsck_exfat: "The bitmap needs to be
    /// repaired") and the trashed folder empty: the user agreed to send their item to the Trash
    /// and lost what it held. So an existing item is only ever addressed by its own spelling,
    /// as the staged items are (`arrivedAs`). An entry this stream moved in is not one of
    /// `entries`, so a later offered name that finds it never replaces it.
    static func existingSpelling(of name: String, in dirFD: Int32, among entries: [Inode: [[CChar]]]) -> [CChar]? {
        guard !entries.isEmpty, let path = try? fsPath(name) else { return nil }
        var st = stat()
        guard fstatat(dirFD, path, &st, AT_SYMLINK_NOFOLLOW) == 0, let spellings = entries[Inode(st)] else { return nil }
        let offered = Array(path.prefix { $0 != 0 }) + [0]
        if spellings.contains(offered) { return offered }
        if spellings.count == 1 { return spellings[0] }
        // Hard links to one file: the name that folds to the offered one.
        func text(_ spelling: [CChar]) -> String {
            String(decoding: spelling.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        let folded = ReceivedTree.folded(name)
        return spellings.first { ReceivedTree.folded(text($0)) == folded }
    }

    /// Every entry of the folder `dirFD` by inode, each with its exact spelling (`entries`).
    static func entriesByInode(_ dirFD: Int32) -> [Inode: [[CChar]]] {
        var map: [Inode: [[CChar]]] = [:]
        for name in entries(of: dirFD) ?? [] {
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            map[Inode(st), default: []].append(name)
        }
        return map
    }

    /// Whether any of `names` is taken in `directory`, by the same test `finish()` applies
    /// before it replaces anything: a dangling or looping symlink counts as taken.
    static func anyEntryExists(in directory: URL, named names: [String]) -> Bool {
        let dfd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dfd >= 0 else { return false }
        defer { close(dfd) }
        return names.contains { entryExists(dfd, $0) }
    }

    /// The transfer was cut: an error, a lost connection, or a stop or cancel by either side.
    ///
    /// As upstream does (src/remote.py:483-488, src/transfers.py:195-216), only the top-level
    /// item in progress is discarded: the item the last piece belonged to, even if all its bytes
    /// arrived. The items finished before it (a piece of a later item came after them) are saved
    /// as `finish()` saves them: links made and checked the same way, then the same names and
    /// overwrite rule. Nothing is saved when `finish()` itself failed (other than by a stop), or
    /// was already moving items, or when saving them fails a check: everything still staged is
    /// discarded then. Returns the items saved.
    @discardableResult
    func abort() -> [URL] {
        if let file = current {
            current = nil
            try? file.handle.close()
            // Cut off, and never checked by closeCurrent(): it may be a link record
            // (`XSymRecord`). Dropped by itself first, so that it goes even if something else
            // in the staging folder cannot be removed.
            if let parts = try? PathRules.components(of: file.path),
               let parentFD = try? openDirectory(parts.dropLast().joined(separator: "/")) {
                if let leaf = try? Self.fsPath(parts[parts.count - 1]) { unlinkat(parentFD, leaf, 0) }
                close(parentFD)
            }
        }
        var saved: [URL] = []
        if !moving, !finishing || stoppedInFinish {
            // A check that fails here fails as in finish(): what is still staged goes.
            try? keepFinished(into: &saved)
        }
        removeStaging()
        closeDescriptors()
        return saved
    }

    /// `abort()`'s saving: drops the item in progress, then saves the rest as `finish()` does.
    private func keepFinished(into saved: inout [URL]) throws(Rejection) {
        guard let last = lastTopLevel else { return }
        if let spelling = arrivedAs[last] {
            // Never moved, even if it cannot be removed here: removeStaging() tries again.
            arrivedAs[last] = nil
            if let path = try? Self.fsPath(spelling) { _ = Self.removeEntry(path, in: stagingFD) }
        }
        guard topLevelOrder.contains(where: { arrivedAs[$0] != nil }) else { return }
        if !stoppedInFinish {
            // The links of the dropped item are not made: their folders are gone.
            pendingLinks.removeAll { (try? PathRules.components(of: $0.path))?.first == last }
            try makeLinks()
            applyFolderAttributes()
        }
        try moveStagedItems(into: &saved)
    }

    /// Removes the staging folder and everything left in it, through the descriptors
    /// (`emptyFolder`). `FileManager.removeItem(at: staging)` failed on any entry whose absolute
    /// path is longer than `PATH_MAX`, which items made relative to `stagingFD` easily are, and
    /// stopped there: the hidden folder stayed in the download folder with the peer's files,
    /// a link record still being written among them, which FAT and exFAT read as a link.
    @discardableResult
    private func removeStaging() -> Bool {
        guard stagingFD >= 0, destinationFD >= 0 else { return false }
        return Self.emptyFolder(stagingFD) && unlinkat(destinationFD, stagingName, AT_REMOVEDIR) == 0
    }

    /// Removes `name` from the folder `parentFD`, with everything in it if it is a folder. True
    /// when nothing of it is left, also when it did not exist. Links are removed, never followed.
    static func removeEntry(_ name: [CChar], in parentFD: Int32) -> Bool {
        var st = stat()
        guard fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard st.st_mode & S_IFMT == S_IFDIR else { return unlinkat(parentFD, name, 0) == 0 || errno == ENOENT }
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let emptied = emptyFolder(fd)
        close(fd)
        return emptied && unlinkat(parentFD, name, AT_REMOVEDIR) == 0
    }

    /// Empties the folder `rootFD`, however deep it is, holding at most three descriptors and
    /// never naming more than one path component, so no path length limit applies. Each pass
    /// removes what is directly in `rootFD` and empties every folder there by one level, moving
    /// the folders it holds up into `rootFD` (under fresh names), for the next pass. False when
    /// a pass removes nothing although something is left.
    static func emptyFolder(_ rootFD: Int32) -> Bool {
        var spare = 0
        while true {
            guard let names = entries(of: rootFD) else { return false }
            if names.isEmpty { return true }
            var progress = false
            for name in names {
                var st = stat()
                guard fstatat(rootFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                guard st.st_mode & S_IFMT == S_IFDIR else {
                    if unlinkat(rootFD, name, 0) == 0 { progress = true }
                    continue
                }
                let fd = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { continue }
                for child in entries(of: fd) ?? [] {
                    var cst = stat()
                    guard fstatat(fd, child, &cst, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                    if cst.st_mode & S_IFMT != S_IFDIR {
                        if unlinkat(fd, child, 0) == 0 { progress = true }
                    } else if hoist(child, from: fd, into: rootFD, counter: &spare) {
                        progress = true
                    }
                }
                close(fd)
                if unlinkat(rootFD, name, AT_REMOVEDIR) == 0 { progress = true }
            }
            guard progress else { return false }
        }
    }

    /// Moves the folder `name` from `fd` into `rootFD` under a name nothing there has.
    private static func hoist(_ name: [CChar], from fd: Int32, into rootFD: Int32, counter: inout Int) -> Bool {
        while true {
            counter += 1
            let fresh = Array(".warptransfer-rm-\(counter)".utf8CString)
            if renameatx_np(fd, name, rootFD, fresh, UInt32(RENAME_EXCL)) == 0 { return true }
            switch errno {
            case EEXIST:
                continue   // each refusal is a distinct name already there, so this ends
            case ENOTSUP, EINVAL:
                // File systems without RENAME_EXCL: check, then move.
                var st = stat()
                if fstatat(rootFD, fresh, &st, AT_SYMLINK_NOFOLLOW) == 0 { continue }
                return renameat(fd, name, rootFD, fresh) == 0
            default:
                return false
            }
        }
    }

    /// The names in the folder `fd`, byte for byte as the kernel has them; nil if it cannot be
    /// read.
    private static func entries(of fd: Int32) -> [[CChar]]? {
        let own = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)   // a read position of its own
        guard own >= 0 else { return nil }
        guard let dir = fdopendir(own) else { close(own); return nil }
        defer { closedir(dir) }
        var names: [[CChar]] = []
        while let entry = readdir(dir) {
            let length = Int(entry.pointee.d_namlen)
            var name = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.bindMemory(to: CChar.self).prefix(length)) }
            if name == [46] || name == [46, 46] { continue }   // "." and ".."
            name.append(0)
            names.append(name)
        }
        return names
    }

    private func closeDescriptors() {
        if stagingFD >= 0 { close(stagingFD); stagingFD = -1 }
        if destinationFD >= 0 { close(destinationFD); destinationFD = -1 }
    }

    /// `path` in the bytes Foundation itself hands the kernel (it decomposes, as URLs do), so
    /// what is made here and what URLs built elsewhere name is the same file.
    static func fsPath(_ path: String) throws(Rejection) -> [CChar] {
        var buffer = [CChar](repeating: 0, count: path.utf8.count * 4 + 16)
        guard (path as NSString).getFileSystemRepresentation(&buffer, maxLength: buffer.count) else {
            throw .badPath(path)
        }
        return buffer
    }

    private static func lastError() -> String { String(cString: strerror(errno)) }
}

/// Checks on names and paths a peer sends.
///
/// Every decision about separators, NUL, `.` and `..` is made on UTF-8 bytes, never on Swift
/// `Character`s. A `Character` is an extended grapheme cluster, and a cluster can absorb a `/`:
/// `"/\u{301}"` (slash + combining acute), `"/\u{200D}"` (slash + zero-width joiner),
/// `"/\u{903}"` (slash + a spacing mark) and `"\u{600}/"` (a prepended Arabic sign + slash) are
/// each one `Character`. `name.contains("/")`, `path.split(separator: "/")`,
/// `path.hasPrefix("/")` and `piece == ".."` all miss the separator inside such a cluster, while
/// the kernel splits on the byte 0x2F wherever it is. That once let the offered name
/// `"../\u{301}x"` pass as a single file name and land beside the download folder, and let
/// `"d\u{600}/.."` count as one step down in a link target while it is no step at all on disk.
///
/// Splitting valid UTF-8 at an ASCII byte always leaves valid UTF-8 on both sides (ASCII bytes
/// never occur inside a multi-byte sequence), so each piece converts back to a `String` holding
/// exactly the bytes it had. Canonical decomposition, which Foundation applies on the way to the
/// kernel, never creates or removes a 0x2F, 0x2E or NUL byte, so these checks hold for the
/// on-disk spelling too.
enum PathRules {
    static let slash = UInt8(ascii: "/")
    static let dot = UInt8(ascii: ".")

    /// A single file name we are willing to create.
    static func isValidComponent(_ name: String) -> Bool {
        let bytes = name.utf8
        guard !bytes.isEmpty, bytes.count <= 255, !isDot(name), !isDotDot(name) else { return false }
        guard !bytes.contains(slash), !bytes.contains(0) else { return false }
        return !isNamedFork(name)
    }

    /// `..namedfork`, which the kernel reads as a fork of the file before it: on HFS+ (and
    /// volumes with named streams) "f/..namedfork/rsrc" is f's resource fork, a regular file
    /// with f's number found in no folder, while elsewhere the same path dangles. Refused in
    /// any case, as a name and as a link target component, so it never reaches the disk.
    static func isNamedFork(_ piece: String) -> Bool { piece.lowercased() == "..namedfork" }

    /// The components of a relative path; empty, `.` and `..` components are refused, so
    /// `"a//b"` and `"a/"` are refused too.
    static func components(of path: String) throws(IncomingWriter.Rejection) -> [String] {
        let bytes = path.utf8
        guard !bytes.isEmpty, bytes.count <= 4096, bytes.first != slash else { throw .badPath(path) }
        let parts = split(path, keepingEmpty: true)
        guard parts.allSatisfy(isValidComponent) else { throw .badPath(path) }
        return parts
    }

    /// A link target we would consider at all: relative, not empty, no NUL, at most 1 KiB.
    static func isPlausibleLinkTarget(_ target: String) -> Bool {
        let bytes = target.utf8
        return !bytes.isEmpty && bytes.count <= 1024 && bytes.first != slash && !bytes.contains(0)
    }

    /// A link target's components; empty ones (from `//` or a trailing `/`) are dropped, as
    /// the kernel ignores them.
    static func linkComponents(_ target: String) -> [String] {
        split(target, keepingEmpty: false)
    }

    static func isDot(_ piece: String) -> Bool { piece.utf8.elementsEqual([dot]) }
    static func isDotDot(_ piece: String) -> Bool { piece.utf8.elementsEqual([dot, dot]) }

    /// True when a symlink at `parts` with `target` resolves, lexically, to somewhere inside
    /// the same top-level item. `IncomingWriter` also resolves it through the transfer's other
    /// links (`ReceivedTree`) before making it.
    ///
    /// A target naming a fork (`isNamedFork`) is refused: neither the tree nor the kernel check
    /// (`IncomingWriter.linkStaysInside`) models it, and on HFS+ the kernel check found such a
    /// link to a file of the item outside it and failed the whole transfer. No entry the writer
    /// makes has that name either (`isValidComponent`), and the kernel splices a link's target
    /// in whole components, so no path through this transfer's links can spell one.
    static func isContainedLink(target: String, at parts: [String]) -> Bool {
        guard isPlausibleLinkTarget(target) else { return false }
        var stack = Array(parts.dropLast())
        for piece in linkComponents(target) {
            if isNamedFork(piece) { return false }
            if isDot(piece) { continue }
            if isDotDot(piece) {
                // Never climb to or above the top-level item itself.
                if stack.count <= 1 { return false }
                stack.removeLast()
            } else {
                stack.append(piece)
            }
        }
        return stack.first == parts.first
    }

    /// "name (1).ext", "name (2).ext", ...: the `attempt`th alternative to `name`.
    ///
    /// The extension starts after the last "." byte, unless that is the first or last byte,
    /// everything before it is dots, or the extension holds a space (the rules NSString uses).
    /// The base is shortened a whole `Character` at a time if the result would not fit in 255
    /// bytes once decomposed. Neither half holds a 0x2F byte, so neither does the result.
    static func uniqueName(for name: String, attempt: Int) -> String {
        let bytes = Array(name.utf8)
        var base = name, ext = ""
        if let i = bytes.lastIndex(of: dot), i > 0, i < bytes.count - 1,
           bytes[..<i].contains(where: { $0 != dot }), !bytes[(i + 1)...].contains(UInt8(ascii: " ")) {
            base = String(decoding: bytes[..<i], as: UTF8.self)
            ext = String(decoding: bytes[(i + 1)...], as: UTF8.self)
        }
        let suffix = " (\(attempt))" + (ext.isEmpty ? "" : "." + ext)
        while !base.isEmpty, (base + suffix).decomposedStringWithCanonicalMapping.utf8.count > 255 {
            base.removeLast()
        }
        return base + suffix
    }

    /// Splits on the byte 0x2F. Each piece keeps exactly its bytes (see the type's comment).
    private static func split(_ s: String, keepingEmpty: Bool) -> [String] {
        s.utf8.split(separator: slash, omittingEmptySubsequences: !keepingEmpty)
            .map { String(decoding: $0, as: UTF8.self) }
    }
}

/// A file's identity on its volume, as `stat` reports it.
struct Inode: Hashable {
    let device: Int32
    let number: UInt64
    init(_ st: stat) { device = st.st_dev; number = st.st_ino }
}

/// A path as the writer remembers it: 128 bits of the `String`'s own hash, so that what an
/// item keeps does not grow with its path. Strings Swift calls equal (canonically equivalent:
/// the NFC and NFD spellings of a name) hash alike, so equal paths always get equal keys, as
/// the duplicate and parent checks need. Two different paths share a key only by a 128-bit
/// accident, and `Hasher` is seeded afresh in every process, so a peer cannot aim for one.
struct PathKey: Hashable {
    private let low: Int, high: Int

    init(_ path: String) {
        var a = Hasher(), b = Hasher()
        a.combine(0 as UInt8)
        b.combine(1 as UInt8)
        a.combine(path)
        b.combine(path)
        low = a.finalize()
        high = b.finalize()
    }
}

/// The Minshall-French symlink record: exactly 1067 bytes, "XSym\n", a four-digit length, the
/// target's MD5, the target, then space padding.
///
/// FAT32 and exFAT have no symlinks, so macOS stores one on them as an ordinary file holding
/// this record, and tells a link from a file by the content alone; smbfs does the same on
/// shares without UNIX extensions. So a *file* a peer sends with these bytes is, once the volume
/// is remounted (or the cached vnode recycled), a link to any target the peer chose: absolute,
/// climbing out of the download folder, or even a top-level item. The link checks never see
/// it: they judge kind-3 frames, and this arrived as kind 1.
///
/// The writer drops every such file, on every volume. On APFS it would stay a file, but
/// copying the received folder to a USB stick or a share later would turn it into the link
/// there, unchecked. A genuine file with these bytes is a link in this format that some other
/// machine showed as a file; nothing else is ever exactly this.
enum XSymRecord {
    static let size: UInt64 = 1067
    static let magic = Array("XSym\n".utf8)

    static func matches(size: UInt64, head: [UInt8]) -> Bool {
        size == Self.size && head.starts(with: magic)
    }
}

/// What a stream has created under the staging folder, so that a link target can be resolved
/// the way the kernel will resolve it: through the other links of the same transfer.
///
/// A lexical check alone is not enough once links can point at links. With `top/d/up -> ..`,
/// the target `up/../../x` of a link in `top/d` stays inside `top` on paper, but on disk `..`
/// climbs from where `up` points, so it lands beside `top`. Here every link met on the way is
/// followed (at most `maxLinkHops`, as the kernel does), and `..` is allowed only out of a folder
/// this stream made: only there is the parent known. A name this stream did not make (a file, or
/// nothing at all) may be descended into but never climbed out of.
///
/// The tree must hold exactly what will exist on disk, and look names up no more loosely than
/// the volume does. Both once failed together: a skipped link `x` stayed in the tree, so the
/// walk followed it, while on a case-insensitive volume the kernel found the created link `X`
/// in its place and climbed from somewhere else entirely. So:
/// - only links that will be created are entries (`IncomingWriter` removes the ones it skips);
/// - a name is followed only when it matches an entry byte for byte, and no other entry of
///   the same folder folds to the same name (`folded(_:)`: case, diacritics, width, and, through
///   `String` hashing, canonical equivalence). Anything else is unknown. A volume that ignores
///   case or normalization may still find an entry for an unknown name, but only in the same
///   folder, and unknown names are never climbed out of, so the walk stays sound whatever the
///   volume's rules are. On disk a byte-exact name always finds its own entry.
struct ReceivedTree {
    static let root = 0
    static let maxLinkHops = 32
    /// Steps for all the links of one transfer, so a flood of links cannot pin the CPU. Links
    /// left when it runs out are skipped.
    static let resolutionBudget = 1 << 24

    private enum Kind { case directory(Int), link(String) }
    private struct Entry { let kind: Kind; let folded: String }
    /// Per folder, keyed by the exact UTF-8 bytes of the name (never by `String` equality, which
    /// is canonical equivalence and so looser than the bytes the kernel is handed).
    private var entries: [[[UInt8]: Entry]] = [[:]]
    /// Per folder: how many entries share each folded name.
    private var foldedCounts: [[String: Int]] = [[:]]
    private var parent: [Int] = [0]
    private var depth: [Int] = [0]
    /// The top-level folder each folder belongs to (itself at depth 1, 0 for the root).
    private var top: [Int] = [0]

    mutating func addDirectory(_ name: String, in folder: Int) -> Int {
        let node = entries.count
        entries.append([:])
        foldedCounts.append([:])
        parent.append(folder)
        depth.append(depth[folder] + 1)
        top.append(depth[folder] == 0 ? node : top[folder])
        insert(name, .directory(node), in: folder)
        return node
    }

    mutating func addLink(_ name: String, target: String, in folder: Int) {
        insert(name, .link(target), in: folder)
    }

    /// Forgets a link that will not be created. Its name becomes unknown, as it is on disk.
    mutating func removeLink(_ name: String, in folder: Int) {
        let key = Array(name.utf8)
        guard let old = entries[folder][key], case .link = old.kind else { return }
        entries[folder][key] = nil
        uncount(old.folded, in: folder)
    }

    /// The top-level folder `folder` belongs to; 0 for the staging root itself.
    func topLevel(of folder: Int) -> Int { top[folder] }

    private mutating func insert(_ name: String, _ kind: Kind, in folder: Int) {
        let key = Array(name.utf8)
        if let old = entries[folder][key] { uncount(old.folded, in: folder) }
        let folded = Self.folded(name)
        entries[folder][key] = Entry(kind: kind, folded: folded)
        foldedCounts[folder][folded, default: 0] += 1
    }

    private mutating func uncount(_ folded: String, in folder: Int) {
        let left = (foldedCounts[folder][folded] ?? 1) - 1
        foldedCounts[folder][folded] = left > 0 ? left : nil
    }

    /// What `name` in `folder` certainly is, or nil when the walk must treat it as unknown.
    private func lookup(_ name: String, in folder: Int) -> Kind? {
        guard let entry = entries[folder][Array(name.utf8)], foldedCounts[folder][entry.folded] == 1 else {
            return nil
        }
        return entry.kind
    }

    /// A deliberately loose key: names a volume might treat as one name must fold together
    /// (folding more than any volume does only makes more names unknown).
    static func folded(_ name: String) -> String {
        if name.utf8.allSatisfy({ $0 < 0x80 }) { return name.lowercased() }   // the common case, cheaply
        return name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// True when a link in `folder` with `target` ends up inside the same top-level item.
    /// A link directly in the staging root (a top-level link) has no item to stay in.
    func staysInside(target: String, from folder: Int, budget: inout Int) -> Bool {
        guard depth[folder] >= 1, PathRules.isPlausibleLinkTarget(target) else { return false }
        var node = folder
        var unknownDepth = 0
        var pending = Array(PathRules.linkComponents(target).reversed())
        var hops = 0
        while let piece = pending.popLast() {
            budget -= 1
            guard budget > 0 else { return false }
            if PathRules.isDot(piece) { continue }
            if PathRules.isDotDot(piece) {
                guard unknownDepth == 0, depth[node] > 1 else { return false }
                node = parent[node]
                continue
            }
            if unknownDepth > 0 { unknownDepth += 1; continue }
            switch lookup(piece, in: node) {
            case .directory(let child)?:
                node = child
            case .link(let next)?:
                hops += 1
                guard hops <= Self.maxLinkHops, PathRules.isPlausibleLinkTarget(next) else { return false }
                pending.append(contentsOf: PathRules.linkComponents(next).reversed())
            case nil:
                unknownDepth = 1
            }
        }
        return top[node] == top[folder]
    }
}

/// How a volume allocates space (`IncomingWriter.spacePerItem`).
struct Allocation: Equatable, Sendable {
    /// The allocation unit.
    let block: UInt64
    /// Whether the volume keeps extended attributes in "._" files of their own: FAT, exFAT, and
    /// every volume not known to keep them natively (APFS and HFS+ do).
    let sidecars: Bool

    static let unknown = Allocation(block: 4096, sidecars: true)

    init(block: UInt64, sidecars: Bool) {
        self.block = block
        self.sidecars = sidecars
    }

    init(_ st: statfs) {
        let type = withUnsafeBytes(of: st.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        block = st.f_bsize >= 512 ? UInt64(st.f_bsize) : Self.unknown.block
        sidecars = !["apfs", "hfs"].contains(type)
    }
}

enum FreeSpace {
    /// Bytes available on the volume that holds `url`, or will once it is created; nil when
    /// that cannot be told.
    ///
    /// Measured afresh on every call. `URL` caches resource values per URL object and drops the
    /// cache only when the main run loop turns, which the session's actor and the CLI's async
    /// main never see: the session's `downloadDirectory` kept reporting its first reading, so
    /// what transfers wrote after it was never counted. And a folder that does not exist yet
    /// (the CLI's default before its first transfer, or one the user deleted) is measured at
    /// its nearest existing ancestor, the volume it will be created on.
    ///
    /// The folder found is resolved by the kernel (`realpath`) before it is measured, links and
    /// `..` included, as the writer's `open(2)` resolves it. Resource values describe the volume
    /// a link itself is on, not the one it leads to: a download folder (or nearest ancestor)
    /// that was a link to another disk, such as ~/Downloads moved to an external drive, was
    /// measured on the startup disk, and the reserve on the disk the files went to was not kept.
    /// Should resolving be refused (a sandbox may), the folder is measured as given.
    static func available(at url: URL) -> UInt64? {
        guard let path = measuredPath(url) else { return nil }
        var probe = URL(fileURLWithPath: path, isDirectory: true)
        probe.removeAllCachedResourceValues()
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                         .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return UInt64(important)
        }
        return values?.volumeAvailableCapacity.map { UInt64(max(0, $0)) }
    }

    /// How the volume that holds `url`, or will (as `available` finds it), allocates space:
    /// its unit, 4 KiB on APFS and the cluster size on FAT and exFAT (512 bytes to 128 KiB),
    /// and whether it keeps extended attributes in "._" files. When that cannot be told,
    /// 4 KiB and "._" files.
    static func allocation(at url: URL) -> Allocation {
        var st = statfs()
        guard let path = measuredPath(url), statfs(path, &st) == 0 else { return .unknown }
        return Allocation(st)
    }

    /// The same, for the volume the open file or folder `fd` is on.
    static func allocation(fd: Int32) -> Allocation {
        var st = statfs()
        guard fstatfs(fd, &st) == 0 else { return .unknown }
        return Allocation(st)
    }

    /// The folder to measure for `url`: itself or its nearest existing ancestor, resolved by
    /// the kernel (see `available`). Nil when no ancestor exists.
    private static func measuredPath(_ url: URL) -> String? {
        var path = url.path
        while !FileManager.default.fileExists(atPath: path) {
            let up = (path as NSString).deletingLastPathComponent
            guard !up.isEmpty, up != path else { return nil }
            path = up
        }
        if let real = realpath(path, nil) {
            path = String(cString: real)
            free(real)
        }
        return path
    }
}
