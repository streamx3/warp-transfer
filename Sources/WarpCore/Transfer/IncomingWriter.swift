// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpWire

/// Writes an incoming StartTransfer stream to disk, treating every frame as hostile.
///
/// Everything lands in a fresh hidden staging directory next to the destination and is moved
/// into place only when the stream ends cleanly. Existing files are never deleted because of
/// an offer: if a name is taken, the new item is saved under a unique name, or (when the user
/// chose overwrite) the old item is moved to the Trash where the platform has one.
///
/// Checks applied (see the spec's receiver-hardening list):
/// - paths: relative, `/`-separated, no empty / `.` / `..` components, each component a legal
///   file name, first component exactly one of the offered top-level names;
/// - every item's parent must be a directory this stream created (so nothing is ever written
///   through a symlink, and nothing outside the staging directory is reachable);
/// - kinds 1, 2, 3 only; each path at most once; at most the offered number of items;
/// - payload bytes capped at the offered size; inflated chunks capped in size;
/// - symlinks whose target is absolute or climbs out of their top-level item are skipped;
/// - permission bits masked to 0o777, with the owner always able to read and write.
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
        case decompression(String)
        case io(String)

        var description: String {
            switch self {
            case .badTopLevelName(let n): "offered name is not a valid file name: \(n.debugDescription)"
            case .badPath(let p): "invalid path \(p.debugDescription)"
            case .notUnderOfferedItem(let p): "\(p.debugDescription) is not inside an offered item"
            case .unknownKind(let k): "unknown item type \(k)"
            case .duplicatePath(let p): "\(p.debugDescription) was sent twice"
            case .parentMissing(let p): "\(p.debugDescription) arrived before its folder"
            case .tooManyItems(let n): "more items than the \(n) offered"
            case .tooManyBytes(let n): "more data than the \(n) bytes offered"
            case .decompression(let s): "compressed data is invalid: \(s)"
            case .io(let s): s
            }
        }
    }

    static let maxInflatedChunk = 8 << 20
    /// Slack over the offered byte count, for files that grew slightly after the offer.
    static let byteSlack: UInt64 = 1 << 20

    let destination: URL
    let staging: URL
    private let topLevel: Set<String>
    private let topLevelOrder: [String]
    private let expectedCount: UInt64
    private let byteBudget: UInt64
    private let decompress: Bool
    private let overwrite: Bool

    private var seen: Set<String> = []
    private var directories: Set<String> = [""]   // relative paths we created; "" = staging root
    private var deferredDirAttrs: [(path: String, mode: UInt32, mtime: (UInt64, UInt32))] = []
    private var current: (path: String, handle: FileHandle, mode: UInt32, mtime: (UInt64, UInt32))?
    private var currentPath: String?
    private(set) var itemsReceived: UInt64 = 0
    private(set) var bytesWritten: UInt64 = 0
    private var warnings: [String] = []
    private var skippedLinks = 0
    private var lastTopLevel: String?

    init(destination: URL, opKey: UInt64, topLevelNames: [String], expectedCount: UInt64,
         offeredBytes: UInt64, decompress: Bool, overwrite: Bool) throws(Rejection) {
        for name in topLevelNames where !PathRules.isValidComponent(name) {
            throw .badTopLevelName(name)
        }
        guard !topLevelNames.isEmpty else { throw .badTopLevelName("") }
        self.destination = destination
        self.topLevel = Set(topLevelNames)
        self.topLevelOrder = topLevelNames
        self.expectedCount = expectedCount
        self.byteBudget = offeredBytes &+ Self.byteSlack
        self.decompress = decompress
        self.overwrite = overwrite
        let tag = String(UInt64.random(in: 0...UInt64.max), radix: 36)
        staging = destination.appendingPathComponent(".warpcore-\(opKey)-\(tag).partial", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        } catch {
            throw .io("cannot create staging folder: \(error.localizedDescription)")
        }
    }

    /// Handles one frame. Returns the number of payload bytes written.
    @discardableResult
    func receive(_ piece: WirePiece) throws(Rejection) -> Int {
        if piece.path != currentPath {
            try closeCurrent()
            try begin(piece)
        }
        guard piece.kind == ItemKind.file.rawValue, let cur = current, !piece.data.isEmpty else { return 0 }
        var data = piece.data
        if decompress {
            do {
                data = try Zlib.decompress(data, limit: Self.maxInflatedChunk)
            } catch {
                throw .decompression("\(error)")
            }
        }
        guard bytesWritten + UInt64(data.count) <= byteBudget else {
            throw .tooManyBytes(byteBudget - Self.byteSlack)
        }
        do {
            try cur.handle.write(contentsOf: data)
        } catch {
            throw .io("write failed for \(cur.path): \(error.localizedDescription)")
        }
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
        guard !seen.contains(path) else { throw .duplicatePath(path) }
        seen.insert(path)
        itemsReceived += 1
        guard itemsReceived <= expectedCount else { throw .tooManyItems(expectedCount) }

        let parent = parts.dropLast().joined(separator: "/")
        guard directories.contains(parent) else { throw .parentMissing(path) }
        let url = staging.appendingPathComponent(path, isDirectory: kind == .directory)
        let mtime = (piece.stamp.seconds, piece.stamp.micros)

        switch kind {
        case .directory:
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } catch {
                throw .io("cannot create folder \(path): \(error.localizedDescription)")
            }
            directories.insert(path)
            deferredDirAttrs.append((path, piece.mode, mtime))
        case .symlink:
            guard PathRules.isContainedLink(target: piece.linkTarget, at: parts) else {
                skippedLinks += 1
                return
            }
            do {
                try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: piece.linkTarget)
            } catch {
                throw .io("cannot create link \(path): \(error.localizedDescription)")
            }
        case .file:
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw .io("cannot create \(path): \(String(cString: strerror(errno)))") }
            current = (path, FileHandle(fileDescriptor: fd, closeOnDealloc: true), piece.mode, mtime)
        }
    }

    private func closeCurrent() throws(Rejection) {
        guard let cur = current else { return }
        current = nil
        do { try cur.handle.close() } catch { throw .io("close failed for \(cur.path)") }
        let url = staging.appendingPathComponent(cur.path)
        applyAttributes(url, mode: (cur.mode & 0o777) | 0o600, mtime: cur.mtime)
    }

    private func applyAttributes(_ url: URL, mode: UInt32, mtime: (UInt64, UInt32)) {
        _ = chmod(url.path, mode_t(mode))
        if mtime.0 > 0 {
            var times = [timespec(tv_sec: Int(mtime.0), tv_nsec: Int(mtime.1) * 1000),
                         timespec(tv_sec: Int(mtime.0), tv_nsec: Int(mtime.1) * 1000)]
            _ = utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW)
        }
    }

    /// The stream ended without a transport error: move everything into place.
    func finish() throws(Rejection) -> Outcome {
        try closeCurrent()
        // Children before parents, so a read-only folder does not block fixing its contents.
        for entry in deferredDirAttrs.reversed() {
            applyAttributes(staging.appendingPathComponent(entry.path), mode: (entry.mode & 0o777) | 0o700, mtime: entry.mtime)
        }
        let fm = FileManager.default
        var discarded = false
        if itemsReceived < expectedCount, let last = lastTopLevel {
            // The stream stopped early. The item in progress may be cut off, and the protocol
            // carries no sizes to tell, so drop it rather than save a damaged copy.
            try? fm.removeItem(at: staging.appendingPathComponent(last))
            discarded = true
        }
        var saved: [URL] = []
        for name in topLevelOrder {
            let source = staging.appendingPathComponent(name)
            var st = stat()
            guard lstat(source.path, &st) == 0 else { continue }
            var target = destination.appendingPathComponent(name)
            if fm.fileExists(atPath: target.path) || (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil {
                if overwrite {
                    #if os(macOS)
                    if (try? fm.trashItem(at: target, resultingItemURL: nil)) == nil {
                        try? fm.removeItem(at: target)
                    }
                    #else
                    try? fm.removeItem(at: target)
                    #endif
                }
                if fm.fileExists(atPath: target.path) {
                    target = PathRules.uniqueURL(for: name, in: destination)
                }
            }
            do {
                try fm.moveItem(at: source, to: target)
            } catch {
                throw .io("cannot move \(name) into place: \(error.localizedDescription)")
            }
            saved.append(target)
        }
        try? fm.removeItem(at: staging)
        if itemsReceived < expectedCount {
            warnings.append("Received \(itemsReceived) of \(expectedCount) items; the sender stopped early"
                            + (discarded ? " and the incomplete item was discarded." : "."))
        }
        if skippedLinks > 0 {
            warnings.append("Skipped \(skippedLinks) link(s) pointing outside the transfer.")
        }
        return Outcome(savedItems: saved, warnings: warnings, itemsReceived: itemsReceived)
    }

    /// Something went wrong: discard everything received. The destination is untouched.
    func abort() {
        if let cur = current { try? cur.handle.close(); current = nil }
        try? FileManager.default.removeItem(at: staging)
    }
}

enum PathRules {
    /// A single file name we are willing to create.
    static func isValidComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255 else { return false }
        guard !name.contains("/"), !name.unicodeScalars.contains(where: { $0.value == 0 }) else { return false }
        if name.lowercased() == "..namedfork" { return false }
        return true
    }

    static func components(of path: String) throws(IncomingWriter.Rejection) -> [String] {
        guard !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("/") else { throw .badPath(path) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(isValidComponent) else { throw .badPath(path) }
        return parts
    }

    /// True when a symlink at `parts` with `target` resolves, lexically, to somewhere inside
    /// the same top-level item.
    static func isContainedLink(target: String, at parts: [String]) -> Bool {
        guard !target.isEmpty, target.utf8.count <= 1024, !target.hasPrefix("/"),
              !target.unicodeScalars.contains(where: { $0.value == 0 }) else { return false }
        var stack = Array(parts.dropLast())
        for piece in target.split(separator: "/", omittingEmptySubsequences: true) {
            switch piece {
            case ".": continue
            case "..":
                // Never climb to or above the top-level item itself.
                if stack.count <= 1 { return false }
                stack.removeLast()
            default:
                stack.append(String(piece))
            }
        }
        return stack.first == parts.first
    }

    /// "name (1).ext", "name (2).ext", ... the first that does not exist yet.
    static func uniqueURL(for name: String, in directory: URL) -> URL {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        for i in 1... {
            let candidate = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            let url = directory.appendingPathComponent(candidate)
            if !FileManager.default.fileExists(atPath: url.path),
               (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil {
                return url
            }
        }
        fatalError("unreachable")
    }
}

enum FreeSpace {
    static func available(at url: URL) -> UInt64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                       .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return UInt64(important)
        }
        return values?.volumeAvailableCapacity.map { UInt64(max(0, $0)) }
    }
}
