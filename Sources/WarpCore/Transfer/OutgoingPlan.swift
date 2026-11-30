// SPDX-License-Identifier: MPL-2.0

import Foundation
import UniformTypeIdentifiers

/// Item kinds as they travel on the wire.
public enum ItemKind: Int32, Sendable {
    case file = 1
    case directory = 2
    case symlink = 3
}

/// One entry of a send, in the order it will be streamed.
struct OutgoingItem: Sendable, Equatable {
    var relativePath: String
    var kind: ItemKind
    var url: URL
    var mode: UInt32
    var mtimeSeconds: UInt64
    var mtimeMicros: UInt32
    /// Announced size: max(logical, allocated).
    var size: UInt64
    /// Bytes that will be streamed.
    var logicalSize: UInt64
    var linkTarget: String
}

/// Everything needed to offer and then stream a selection.
struct OutgoingPlan: Sendable {
    var items: [OutgoingItem]
    var topLevelNames: [String]
    /// What the offer announces: the sum over every entry of max(logical size, allocated
    /// size). Receivers use it for their free-space check, so it errs on the large side.
    var announcedBytes: UInt64
    /// Bytes that will actually be streamed.
    var payloadBytes: UInt64
    var title: String
    var mimeType: String

    var itemCount: UInt64 { UInt64(items.count) }

    enum BuildError: Error, Equatable {
        case empty
        case notFound(String)
        case unreadable(String, Int32)
    }

    /// Walks the selection into a flat pre-order list: every directory before its contents,
    /// each subtree complete before the next sibling. Symlinks named directly in the
    /// selection are followed; symlinks found inside directories are sent as symlinks.
    /// Sockets, FIFOs and device nodes are skipped, and so is Finder's `.DS_Store` inside
    /// directories (the open panel creates one in any folder it shows); a `.DS_Store` named
    /// directly in the selection is sent like any file.
    static func build(urls: [URL]) throws(BuildError) -> OutgoingPlan {
        guard !urls.isEmpty else { throw .empty }
        var items: [OutgoingItem] = []
        var topLevel: [String] = []
        for url in urls {
            let name = wireName(url.standardizedFileURL.lastPathComponent)
            topLevel.append(name)
            var st = stat()
            guard stat(url.path, &st) == 0 else {
                if errno == ENOENT { throw .notFound(url.path) }
                throw .unreadable(url.path, errno)
            }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                items.append(item(name, .directory, url, st, link: ""))
                try walk(directory: url, relative: name, into: &items)
            } else if (st.st_mode & S_IFMT) == S_IFREG {
                items.append(item(name, .file, url, st, link: ""))
            } else {
                throw .unreadable(url.path, EINVAL)
            }
        }
        let announced = items.reduce(UInt64(0)) { $0 + $1.size }
        let payload = items.reduce(UInt64(0)) { $0 + ($1.kind == .file ? $1.logicalSize : 0) }
        let title = items.count == 1 ? topLevel[0] : "\(items.count) files"
        let mime: String
        if urls.count == 1 {
            mime = items.first?.kind == .directory ? "inode/directory" : mimeType(for: urls[0])
        } else {
            mime = "application/octet-stream"
        }
        return OutgoingPlan(items: items, topLevelNames: topLevel, announcedBytes: announced,
                            payloadBytes: payload, title: title, mimeType: mime)
    }

    /// Desktop metadata that is never meant to travel with a folder.
    static let skippedInDirectories: Set<String> = [".DS_Store"]

    /// The spelling a name takes on the wire: precomposed Unicode (NFC).
    ///
    /// Foundation hands us decomposed (NFD) names whatever the disk holds: `URL(fileURLWithPath:)`,
    /// `appendingPathComponent`, `standardizedFileURL` and bookmark resolution all decompose,
    /// while `contentsOfDirectory(atPath:)` and `readlink` return the stored bytes, which may be
    /// either form. Linux peers send NFC and treat names as raw bytes: upstream checks each chunk
    /// path with a plain string prefix test and creates it byte for byte, so an NFD "Ölçü.txt"
    /// lands as a second, look-alike name. Every name and link target we send goes through here,
    /// component by component, so the offer's names and each path's first component stay
    /// identical byte for byte. Only what goes on the wire changes; disk access still starts
    /// from the names as found.
    static func wireName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping
    }

    private static func walk(directory: URL, relative: String, into items: inout [OutgoingItem]) throws(BuildError) {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw .unreadable(directory.path, EACCES)
        }
        for child in names.sorted() where !skippedInDirectories.contains(child) {
            let url = directory.appendingPathComponent(child)
            var st = stat()
            guard lstat(url.path, &st) == 0 else { throw .unreadable(url.path, errno) }
            let rel = relative + "/" + wireName(child)
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                items.append(item(rel, .directory, url, st, link: ""))
                try walk(directory: url, relative: rel, into: &items)
            case S_IFREG:
                items.append(item(rel, .file, url, st, link: ""))
            case S_IFLNK:
                // Same spelling as the names, so a relative link still finds its sibling on a
                // receiver whose file system tells the two forms apart.
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? ""
                items.append(item(rel, .symlink, url, st, link: wireName(target)))
            default:
                continue
            }
        }
    }

    private static func item(_ rel: String, _ kind: ItemKind, _ url: URL, _ st: stat, link: String) -> OutgoingItem {
        let logical = UInt64(max(0, st.st_size))
        let allocated = UInt64(max(0, st.st_blocks)) * 512
        return OutgoingItem(relativePath: rel, kind: kind, url: url,
                            mode: UInt32(st.st_mode) & 0o777,
                            mtimeSeconds: UInt64(max(0, st.st_mtimespec.tv_sec)),
                            mtimeMicros: UInt32(max(0, st.st_mtimespec.tv_nsec / 1000)),
                            size: max(logical, allocated), logicalSize: logical, linkTarget: link)
    }

    static func mimeType(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
