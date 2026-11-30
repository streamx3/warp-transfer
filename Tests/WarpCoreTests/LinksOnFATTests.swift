// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
import WarpWire
@testable import WarpCore

/// Links to files, received into FAT32 and exFAT download folders.
///
/// A received relative link to a file failed the whole transfer there ("the link ... leads
/// outside the item it came with"), even with the file beside it; links to folders worked, and
/// APFS was fine. The kernel check compared where the link leads with the number the file had
/// when it was created, and these volumes renumber files: macOS numbers a file there by its
/// first cluster, which it gets only once data is written, and an empty file by a counter that
/// moves whenever its directory entry is rewritten (chmod, utimes) or its vnode is recycled.
/// So an upstream folder holding a link to a file could not be received onto a USB stick.
@Suite(.serialized) struct LinksOnFATTests {
    /// File system, image size and newfs arguments: each FAT kind with its default clusters and
    /// with the smallest, and APFS and HFS+ for comparison (HFS+ is where a file's resource fork
    /// can be reached by path: see `skippedCases`).
    static let volumes: [(fs: String, size: String, fsargs: String?)] = [
        ("MS-DOS FAT32", "300m", nil),     // 4 KiB clusters
        ("MS-DOS FAT32", "64m", "-c 1"),   // 512-byte clusters
        ("ExFAT", "64m", nil),             // 4 KiB clusters
        ("ExFAT", "64m", "-b 512"),        // 512-byte clusters
        ("APFS", "64m", nil),
        ("HFS+", "64m", nil),
    ]

    static func label(_ volume: Int) -> String {
        let v = volumes[volume]
        return v.fs + (v.fsargs.map { " " + $0 } ?? "")
    }

    /// Runs `body` on a fresh volume of `volumes[volume]`, which is detached afterwards whether
    /// `body` succeeds or not (only a crash would leave it attached).
    static func onVolume(_ volume: Int, _ body: (URL) throws -> Void) throws {
        let v = volumes[volume]
        let s = try Scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let image = s.url("volume.dmg").path, mount = s.url("mnt")
        try XSymRecordTests.hdiutil(["create", "-size", v.size, "-fs", v.fs, "-volname", "WCLINKS", "-o", image]
                                    + (v.fsargs.map { ["-fsargs", $0] } ?? []))
        try s.dir("mnt")
        try XSymRecordTests.hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path])
        defer { _ = try? XSymRecordTests.hdiutil(["detach", mount.path, "-force"]) }
        try body(mount)
    }

    /// A file's frames: one per chunk, or a single empty frame.
    static func file(_ path: String, _ chunks: [Data]) -> [WirePiece] {
        chunks.isEmpty ? [piece(path)] : chunks.map { piece(path, data: $0) }
    }

    static func text(_ s: String) -> Data { Data(s.utf8) }

    /// Three chunks of 3,000 bytes: the file gets clusters one chunk at a time, 18 of 512 bytes
    /// or 3 of 4 KiB.
    static let chunks = (0..<3).map { i in Data((0..<3000).map { UInt8(truncatingIfNeeded: $0 * 7 + i) }) }

    /// One transfer: its top-level names, its frames, what must read back through which paths
    /// (relative to the download folder), the links that must not exist, and how many links
    /// it must skip.
    struct Case {
        let label: String
        var names = ["top"]
        let frames: [WirePiece]
        let reads: [(String, Data)]
        var absent: [String] = []
        var skipped = 0
    }

    static let keptCases: [Case] = [
        Case(label: "a file written in three frames",
             frames: [piece("top", 2)] + file("top/a.txt", ["abc", "def", "ghi"].map(text))
                + [piece("top/l", 3, link: "a.txt")],
             reads: [("top/l", text("abcdefghi"))]),
        Case(label: "an empty file",
             frames: [piece("top", 2)] + file("top/e.txt", []) + [piece("top/l", 3, link: "e.txt")],
             reads: [("top/l", Data())]),
        Case(label: "a file of several clusters",
             frames: [piece("top", 2)] + file("top/big.bin", chunks) + [piece("top/l", 3, link: "big.bin")],
             reads: [("top/l", chunks.reduce(Data(), +))]),
        Case(label: "a file in a sibling folder",
             frames: [piece("top", 2), piece("top/a", 2)] + file("top/a/f.txt", [text("sib")])
                + [piece("top/b", 2), piece("top/b/l", 3, link: "../a/f.txt")],
             reads: [("top/b/l", text("sib"))]),
        Case(label: "a chain of links to a file",
             frames: [piece("top", 2), piece("top/l1", 3, link: "l2")] + file("top/f.txt", [text("chain")])
                + [piece("top/l2", 3, link: "f.txt")],
             reads: [("top/l1", text("chain")), ("top/l2", text("chain"))]),
        Case(label: "a chain of links to an empty file",
             frames: [piece("top", 2)] + file("top/e.txt", [])
                + [piece("top/l1", 3, link: "l2"), piece("top/l2", 3, link: "e.txt")],
             reads: [("top/l1", Data()), ("top/l2", Data())]),
        Case(label: "a file through a link to a folder",
             frames: [piece("top", 2), piece("top/sub", 2)] + file("top/sub/f.txt", [text("deep")])
                + [piece("top/s", 3, link: "sub"), piece("top/l", 3, link: "s/f.txt")],
             reads: [("top/l", text("deep"))]),
        Case(label: "a folder",
             frames: [piece("top", 2), piece("top/sub", 2)] + file("top/sub/f.txt", [text("x")])
                + [piece("top/l", 3, link: "sub")],
             reads: [("top/l/f.txt", text("x"))]),
    ]

    /// Links that leave their item, or that name a file's fork: skipped (the lexical walk
    /// refuses them before anything exists), and the rest of the transfer is saved.
    static let skippedCases: [Case] = [
        // On HFS+ "f/..namedfork/rsrc" is f's resource fork, a regular file with f's number,
        // found in no folder ("f/..namedfork" is not one), so the kernel check refused it and the
        // whole transfer failed; elsewhere it dangles. The lexical walk now skips it everywhere.
        Case(label: "a file's resource fork",
             frames: [piece("top", 2)] + file("top/f", [text("f")])
                + [piece("top/l", 3, link: "f/..namedfork/rsrc"), piece("top/m", 3, link: "f//..namedfork/rsrc"),
                   piece("top/n", 3, link: "f/..namedfork/../../..")],
             reads: [("top/f", text("f"))], absent: ["top/l", "top/m", "top/n"], skipped: 3),
        Case(label: "a file of another item", names: ["top", "other"],
             frames: [piece("top", 2), piece("top/l", 3, link: "../other/x.txt"), piece("other", 2)]
                + file("other/x.txt", [text("x")]),
             reads: [("other/x.txt", text("x"))], absent: ["top/l"], skipped: 1),
        Case(label: "a file outside the download folder",
             frames: [piece("top", 2)] + file("top/a.txt", [text("a")])
                + [piece("top/l", 3, link: "../../outside.txt"), piece("top/m", 3, link: "../outside.txt")],
             reads: [("top/a.txt", text("a"))], absent: ["top/l", "top/m"], skipped: 2),
    ]

    /// Receives `c` into `dest`; returns the error that failed it, if any (after an abort, as
    /// the session does).
    static func receive(_ c: Case, into dest: URL) -> (any Error)? {
        let bytes = c.frames.reduce(0) { $0 + UInt64($1.data.count) }
        do {
            let w = try IncomingWriter(destination: dest, opKey: 5, topLevelNames: c.names,
                                       expectedCount: UInt64(Set(c.frames.map(\.path)).count),
                                       offeredBytes: bytes, decompress: false, overwrite: false)
            do {
                for f in c.frames { try w.receive(f) }
                let out = try w.finish()
                #expect(out.savedItems.map(\.lastPathComponent) == c.names, "\(c.label)")
                #expect(out.warnings == (c.skipped > 0 ? ["Skipped \(c.skipped) link(s) pointing outside the transfer."] : []),
                        "\(c.label)")
                return nil
            } catch {
                w.abort()
                return error
            }
        } catch {
            return error
        }
    }

    /// The writer end to end: every link to a file inside its item is kept and leads to the
    /// file's bytes; links that leave the item are skipped and nothing escapes.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: volumes.indices)
    func linksToFilesAreReceived(volume: Int) throws {
        try Self.onVolume(volume) { mount in
            try Data("outside".utf8).write(to: mount.appendingPathComponent("outside.txt"))
            for (i, c) in (Self.keptCases + Self.skippedCases).enumerated() {
                let label = "\(Self.label(volume)), link to \(c.label)"
                let dest = mount.appendingPathComponent("dl\(i)")
                let failure = Self.receive(c, into: dest)
                #expect(failure == nil, "\(label): \(failure.map { "\($0)" } ?? "")")
                for (path, data) in c.reads {
                    #expect((try? Data(contentsOf: dest.appendingPathComponent(path))) == data, "\(label): \(path)")
                }
                for path in c.absent {
                    var st = stat()
                    #expect(lstat(dest.appendingPathComponent(path).path, &st) != 0, "\(label): \(path) exists")
                }
                // The links that were kept still say what was sent.
                for f in c.frames where f.kind == 3 && !c.absent.contains(f.path) {
                    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: dest.appendingPathComponent(f.path).path))
                            == f.linkTarget, "\(label): \(f.path)")
                }
            }
            #expect((try? Data(contentsOf: mount.appendingPathComponent("outside.txt"))) == Data("outside".utf8))
        }
    }

    /// The kernel check by itself, which the writer only reaches with links the lexical walk let
    /// through: every verdict of `kernelCheckJudgesWhereLinksReallyLead` on the volume. Links to
    /// files inside the item (empty, written in chunks, in a sibling folder, through a chain of
    /// links or a link to a folder) are found inside even though every file's entry is rewritten
    /// after the folders and links were measured; every link to a folder or file outside the
    /// item, in another item or in no item, or through a link the stream did not make, is not.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: volumes.indices)
    func kernelCheckOnTheVolume(volume: Int) throws {
        try Self.onVolume(volume) { mount in
            // A folder of its own: a staging folder is never the root of a volume.
            let root = mount.appendingPathComponent("k")
            try #require(mkdir(root.path, 0o755) == 0)
            try GraphemeSeparatorTests.judgeLinks(under: root)
        }
    }

    /// What the check rests on, measured: on these volumes a folder and a link keep their
    /// number while files around them are created, written and have their entries rewritten,
    /// and while their own entries are rewritten. (Files do not: see the suite's comment.)
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: volumes.indices)
    func foldersAndLinksKeepTheirNumbers(volume: Int) throws {
        try Self.onVolume(volume) { mount in
            let base = mount.path + "/d"
            func number(_ rel: String) -> UInt64? {
                var st = stat()
                return lstat(base + rel, &st) == 0 ? st.st_ino : nil
            }
            try #require(mkdir(base, 0o755) == 0)
            let folder = try #require(number(""))
            try #require(symlink("a.txt", base + "/l") == 0)
            let link = try #require(number("/l"))
            let t = [timespec(tv_sec: 2_000_000, tv_nsec: 0), timespec(tv_sec: 2_000_000, tv_nsec: 0)]
            for name in ["a.txt", "e.txt"] {
                let fd = open(base + "/" + name, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                try #require(fd >= 0)
                for chunk in name == "a.txt" ? Self.chunks : [] { _ = chunk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } }
                _ = fchmod(fd, 0o644)
                _ = futimens(fd, t)
                close(fd)
            }
            try #require(mkdir(base + "/sub", 0o755) == 0)
            for rel in ["", "/l", "/a.txt", "/e.txt"] {
                try #require(utimensat(AT_FDCWD, base + rel, t, AT_SYMLINK_NOFOLLOW) == 0, "\(rel)")
            }
            _ = chmod(base, 0o700)
            #expect(number("") == folder, "\(Self.label(volume))")
            #expect(number("/l") == link, "\(Self.label(volume))")
        }
    }
}
