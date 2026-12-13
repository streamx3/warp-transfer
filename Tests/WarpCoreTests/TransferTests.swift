// SPDX-License-Identifier: MPL-2.0

import CryptoKit
import Foundation
import Testing
import WarpWire
@testable import WarpCore

/// A scratch directory per test.
struct Scratch {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("warptransfer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func url(_ rel: String) -> URL { root.appendingPathComponent(rel) }
    func write(_ rel: String, _ data: Data) throws {
        let u = url(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: u)
    }
    func dir(_ rel: String) throws {
        try FileManager.default.createDirectory(at: url(rel), withIntermediateDirectories: true)
    }
}

func pieces(_ plan: OutgoingPlan, block: Int, compress: Bool = false) async throws -> [WirePiece] {
    var out: [WirePiece] = []
    try await PieceSource(plan: plan, blockSize: block, compress: compress)
        .run(isCancelled: { false }, progress: { _ in }, emit: { out.append($0) })
    return out
}

func piece(_ path: String, _ kind: Int32 = 1, data: Data = Data(), link: String = "", mode: UInt32 = 0o644) -> WirePiece {
    var p = WirePiece()
    p.path = path; p.kind = kind; p.data = data; p.linkTarget = link; p.mode = mode
    return p
}

/// Sends the folder `top` holding three nested folders with 250-byte names and, in the last,
/// a file with a 200-byte name and `data`: 955 bytes of path, which the writer creates
/// relative to its staging folder, but past `PATH_MAX` (1024) once under the download folder.
func sendDeepItem(_ top: String, to w: IncomingWriter, data: Data) throws {
    try w.receive(piece(top, 2))
    var path = top
    for c in ["x", "y", "z"] {
        path += "/" + String(repeating: c, count: 250)
        try w.receive(piece(path, 2))
    }
    try w.receive(piece(path + "/" + String(repeating: "f", count: 200), data: data))
}

@Suite struct FramingTests {
    @Test func preOrderAndBlockFraming() async throws {
        let s = try Scratch()
        try s.dir("src/top/empty")
        try s.write("src/top/a.bin", Data(count: 10))
        try s.write("src/top/sub/b.bin", Data(count: 8))      // exact multiple of block 4
        try s.write("src/top/zero", Data())
        try FileManager.default.createSymbolicLink(atPath: s.url("src/top/link").path, withDestinationPath: "a.bin")
        let plan = try OutgoingPlan.build(urls: [s.url("src/top")])

        #expect(plan.topLevelNames == ["top"])
        #expect(plan.items.map(\.relativePath) == ["top", "top/a.bin", "top/empty", "top/link", "top/sub", "top/sub/b.bin", "top/zero"])
        #expect(plan.title == "7 files")
        #expect(plan.mimeType == "inode/directory")

        let frames = try await pieces(plan, block: 4)
        let summary = frames.map { "\($0.path):\($0.kind):\($0.data.count):\($0.hasStamp ? "t" : "-")" }
        #expect(summary == [
            "top:2:0:t",
            "top/a.bin:1:4:t", "top/a.bin:1:4:-", "top/a.bin:1:2:-",
            "top/empty:2:0:t",
            "top/link:3:0:t",
            "top/sub:2:0:t",
            "top/sub/b.bin:1:4:t", "top/sub/b.bin:1:4:-", "top/sub/b.bin:1:0:-",
            "top/zero:1:0:t",
        ])
        #expect(frames.first { $0.kind == 3 }?.linkTarget == "a.bin")
    }

    @Test func singleFileTitleAndMime() throws {
        let s = try Scratch()
        try s.write("photo.png", Data([1, 2, 3]))
        let plan = try OutgoingPlan.build(urls: [s.url("photo.png")])
        #expect(plan.title == "photo.png")
        #expect(plan.mimeType == "image/png")
        #expect(plan.itemCount == 1)
        #expect(plan.payloadBytes == 3)
        #expect(plan.announcedBytes >= 3)
    }

    @Test func finderMetadataSkippedInsideFoldersOnly() throws {
        let s = try Scratch()
        try s.write("src/top/a.txt", Data("a".utf8))
        try s.write("src/top/.DS_Store", Data(count: 6148))
        try s.write("src/top/sub/.DS_Store", Data(count: 6148))
        try s.write("src/top/sub/.hidden", Data("h".utf8))   // other dotfiles still travel
        try s.write("src/.DS_Store", Data(count: 10))         // picked explicitly: sent

        let plan = try OutgoingPlan.build(urls: [s.url("src/top"), s.url("src/.DS_Store")])
        #expect(plan.items.map(\.relativePath) == ["top", "top/a.txt", "top/sub", "top/sub/.hidden", ".DS_Store"])
        #expect(plan.itemCount == 5)
        #expect(plan.payloadBytes == 1 + 1 + 10)
        #expect(plan.topLevelNames == ["top", ".DS_Store"])
    }

    @Test func missingFileIsReported() {
        #expect(throws: OutgoingPlan.BuildError.notFound("/nonexistent/x")) {
            try OutgoingPlan.build(urls: [URL(fileURLWithPath: "/nonexistent/x")])
        }
    }
}

@Suite struct RoundTripTests {
    @Test(arguments: [false, true])
    func directoryTreeSurvives(compress: Bool) async throws {
        let s = try Scratch()
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 2654435761 >> 7) })
        try s.write("src/tree/one.txt", Data("hello".utf8))
        try s.write("src/tree/deep/er/big.bin", big)
        try s.write("src/solo.txt", Data("solo".utf8))
        try FileManager.default.createSymbolicLink(atPath: s.url("src/tree/deep/ok-link").path, withDestinationPath: "../one.txt")
        let plan = try OutgoingPlan.build(urls: [s.url("src/tree"), s.url("src/solo.txt")])
        let frames = try await pieces(plan, block: 64 * 1024, compress: compress)

        let dest = s.url("dest")
        let w = try IncomingWriter(destination: dest, opKey: 1, topLevelNames: plan.topLevelNames,
                                   expectedCount: plan.itemCount, offeredBytes: plan.announcedBytes,
                                   decompress: compress, overwrite: false)
        for f in frames { try w.receive(f) }
        let outcome = try w.finish()
        #expect(outcome.warnings.isEmpty)
        #expect(outcome.savedItems.map(\.lastPathComponent) == ["tree", "solo.txt"])
        #expect(try Data(contentsOf: dest.appendingPathComponent("tree/deep/er/big.bin")) == big)
        #expect(try Data(contentsOf: dest.appendingPathComponent("tree/deep/ok-link")) == Data("hello".utf8))
        #expect(try String(contentsOf: dest.appendingPathComponent("solo.txt"), encoding: .utf8) == "solo")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { $0.hasPrefix(".warptransfer") }
        #expect(leftovers.isEmpty)
    }

    @Test func existingNamesAreKeptNotOverwritten() throws {
        let s = try Scratch()
        try s.write("dest/report.pdf", Data("old".utf8))
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 2, topLevelNames: ["report.pdf"],
                                   expectedCount: 1, offeredBytes: 3, decompress: false, overwrite: false)
        try w.receive(piece("report.pdf", data: Data("new".utf8)))
        let out = try w.finish()
        #expect(out.savedItems.map(\.lastPathComponent) == ["report (1).pdf"])
        #expect(try String(contentsOf: s.url("dest/report.pdf"), encoding: .utf8) == "old")
    }

    @Test func truncatedStreamWarnsAndKeepsWhatArrived() throws {
        let s = try Scratch()
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 3, topLevelNames: ["a", "b"],
                                   expectedCount: 2, offeredBytes: 10, decompress: false, overwrite: false)
        try w.receive(piece("a", data: Data("x".utf8)))
        try w.receive(piece("b", data: Data("partial".utf8)))
        let w2 = try IncomingWriter(destination: s.url("dest2"), opKey: 3, topLevelNames: ["a", "b", "c"],
                                    expectedCount: 3, offeredBytes: 100, decompress: false, overwrite: false)
        try w2.receive(piece("a", data: Data("x".utf8)))
        try w2.receive(piece("b", data: Data("partial".utf8)))
        let out = try w2.finish()
        #expect(out.warnings.count == 1)
        // "a" completed before "b" began; "b" was in progress when the stream ended.
        #expect(FileManager.default.fileExists(atPath: s.url("dest2/a").path))
        #expect(!FileManager.default.fileExists(atPath: s.url("dest2/b").path))
        w.abort()
    }

    /// The incomplete last item was removed with `FileManager.removeItem`, which fails on an
    /// entry whose absolute path passes `PATH_MAX`. The failure was ignored: the cut-off item
    /// was saved under a warning saying it had been discarded, and with overwrite on, the
    /// user's own item of that name went to the Trash (on iOS, was deleted) to make room for it.
    @Test(arguments: [false, true])
    func deepIncompleteItemIsDiscarded(overwrite: Bool) throws {
        let s = try Scratch()
        try s.write("dest/b/mine.txt", Data("users own".utf8))
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 5, topLevelNames: ["a", "b"],
                                   expectedCount: 100, offeredBytes: 1000, decompress: false, overwrite: overwrite)
        try w.receive(piece("a", data: Data("complete".utf8)))
        try sendDeepItem("b", to: w, data: Data("TRUNCATED-HALF-OF-A-FILE".utf8))
        let out = try w.finish()
        #expect(out.savedItems.map(\.lastPathComponent) == ["a"])
        #expect(out.warnings.contains { $0.hasSuffix("the incomplete item was discarded.") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest").path).sorted() == ["a", "b"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest/b").path) == ["mine.txt"])
        #expect(try String(contentsOf: s.url("dest/b/mine.txt"), encoding: .utf8) == "users own")
    }

    /// An incomplete item that cannot be discarded at all (here it holds a file made immutable)
    /// fails the transfer: nothing is moved into place, rather than the item being saved.
    @Test func undiscardableIncompleteItemFailsTheTransfer() throws {
        let s = try Scratch()
        defer {   // whatever happened, leave nothing immutable behind
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/chflags")
            p.arguments = ["-R", "nouchg", s.root.path]
            try? p.run()
            p.waitUntilExit()
        }
        try s.write("dest/b/mine.txt", Data("users own".utf8))
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 6, topLevelNames: ["a", "b"],
                                   expectedCount: 100, offeredBytes: 1000, decompress: false, overwrite: false)
        try w.receive(piece("a", data: Data("complete".utf8)))
        try w.receive(piece("b", 2))
        try w.receive(piece("b/half.txt", data: Data("TRUNCATED".utf8)))
        let locked = w.staging.appendingPathComponent("b/locked")
        try Data().write(to: locked)
        try #require(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        #expect(throws: IncomingWriter.Rejection.self) { try w.finish() }
        let shown = try FileManager.default.contentsOfDirectory(atPath: s.url("dest").path).filter { !$0.hasPrefix(".") }
        #expect(shown == ["b"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest/b").path) == ["mine.txt"])
        _ = chflags(locked.path, 0)
        w.abort()
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest").path) == ["b"])
    }

    @Test func abortLeavesDestinationUntouched() throws {
        let s = try Scratch()
        try s.write("dest/keep.txt", Data("keep".utf8))
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 4, topLevelNames: ["keep.txt"],
                                   expectedCount: 1, offeredBytes: 10, decompress: false, overwrite: true)
        try w.receive(piece("keep.txt", data: Data("evil".utf8)))
        w.abort()
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest").path) == ["keep.txt"])
        #expect(try String(contentsOf: s.url("dest/keep.txt"), encoding: .utf8) == "keep")
    }
}

/// Frames a malicious or broken peer could send. Every one must be refused.
@Suite struct HostilePeerTests {
    func writer(_ s: Scratch, names: [String] = ["top"], count: UInt64 = 10, bytes: UInt64 = 1000,
                compress: Bool = false) throws -> IncomingWriter {
        try IncomingWriter(destination: s.url("dest"), opKey: 9, topLevelNames: names, expectedCount: count,
                           offeredBytes: bytes, decompress: compress, overwrite: false)
    }

    @Test(arguments: ["../escape", "/etc/passwd", "top/../../x", "top//x", "top/./x", "", "top/..namedfork/rsrc"])
    func traversalPathsRejected(path: String) throws {
        let s = try Scratch()
        let w = try writer(s)
        try w.receive(piece("top", 2))
        #expect(throws: IncomingWriter.Rejection.self) { try w.receive(piece(path)) }
        w.abort()
    }

    @Test(arguments: ["..", "a/b", ".", ""])
    func badOfferedNamesRejected(name: String) throws {
        let s = try Scratch()
        #expect(throws: IncomingWriter.Rejection.self) { try writer(s, names: [name]) }
    }

    @Test func prefixLookalikeRejected() throws {
        // A raw string-prefix check would let "topper/x" through when "top" was offered.
        let s = try Scratch()
        let w = try writer(s)
        #expect(throws: IncomingWriter.Rejection.notUnderOfferedItem("topper")) { try w.receive(piece("topper")) }
    }

    @Test func writeThroughSymlinkRejected() throws {
        let s = try Scratch()
        let w = try writer(s)
        try w.receive(piece("top", 2))
        try w.receive(piece("top/link", 3, link: "."))          // contained, so it is created
        #expect(throws: IncomingWriter.Rejection.parentMissing("top/link/x")) {
            try w.receive(piece("top/link/x", data: Data("x".utf8)))
        }
        w.abort()
    }

    @Test(arguments: ["/etc", "../outside", "../../x", "sub/../../.."])
    func escapingSymlinksSkipped(target: String) throws {
        let s = try Scratch()
        let w = try writer(s, count: 2)
        try w.receive(piece("top", 2))
        try w.receive(piece("top/l", 3, link: target))
        let out = try w.finish()
        #expect(out.warnings.contains { $0.contains("Skipped 1 link") })
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/l").path)) == nil)
    }

    @Test(arguments: [Int32(0), 4, 5, 6, -1, 99])
    func unknownKindRejected(kind: Int32) throws {
        let s = try Scratch()
        let w = try writer(s)
        #expect(throws: IncomingWriter.Rejection.unknownKind(kind)) { try w.receive(piece("top", kind)) }
        w.abort()
    }

    @Test func moreItemsThanOfferedRejected() throws {
        let s = try Scratch()
        let w = try writer(s, names: ["a", "b"], count: 1)
        try w.receive(piece("a"))
        #expect(throws: IncomingWriter.Rejection.tooManyItems(1)) { try w.receive(piece("b")) }
        w.abort()
    }

    @Test func moreBytesThanOfferedRejected() throws {
        let s = try Scratch()
        let w = try writer(s, bytes: 10)
        let chunk = Data(count: 600 * 1024)
        try w.receive(piece("top", data: chunk))
        #expect(throws: IncomingWriter.Rejection.tooManyBytes(10)) { try w.receive(piece("top", data: chunk)) }
        w.abort()
    }

    @Test func zipBombChunkRejected() throws {
        let s = try Scratch()
        let w = try writer(s, bytes: 1 << 40, compress: true)
        let bomb = try Zlib.compress(Data(count: 64 << 20))
        #expect(throws: IncomingWriter.Rejection.self) { try w.receive(piece("top", data: bomb)) }
        w.abort()
    }

    @Test func duplicatePathRejected() throws {
        let s = try Scratch()
        let w = try writer(s, names: ["a", "b"])
        try w.receive(piece("a"))
        try w.receive(piece("b"))
        #expect(throws: IncomingWriter.Rejection.duplicatePath("a")) { try w.receive(piece("a")) }
        w.abort()
    }

    @Test func childBeforeParentRejected() throws {
        let s = try Scratch()
        let w = try writer(s)
        #expect(throws: IncomingWriter.Rejection.parentMissing("top/x")) { try w.receive(piece("top/x")) }
        w.abort()
    }

    @Test func dangerousModeBitsMasked() throws {
        let s = try Scratch()
        let w = try writer(s, count: 1)
        try w.receive(piece("top", data: Data("x".utf8), mode: 0o6777))
        _ = try w.finish()
        let attrs = try FileManager.default.attributesOfItem(atPath: s.url("dest/top").path)
        let mode = (attrs[.posixPermissions] as! NSNumber).uint16Value
        #expect(mode & 0o7000 == 0)
    }

    @Test func unreadableModeStillOwnerReadable() throws {
        let s = try Scratch()
        let w = try writer(s, count: 1)
        try w.receive(piece("top", data: Data("x".utf8), mode: 0))
        _ = try w.finish()
        #expect(FileManager.default.isReadableFile(atPath: s.url("dest/top").path))
    }

    @Test func outOfRangeTimestampIsIgnored() throws {
        // Int(UInt64.max) traps; a stamp is the peer's to choose.
        let s = try Scratch()
        let w = try writer(s, count: 1)
        var p = piece("top", data: Data("x".utf8))
        p.stamp.seconds = .max
        p.stamp.micros = .max
        try w.receive(p)
        _ = try w.finish()
        #expect(try String(contentsOf: s.url("dest/top"), encoding: .utf8) == "x")
    }

    /// A peer chooses the announced total. Near `UInt64.max` it wrapped the free-space sum and
    /// the writer's budget (which then also trapped while reporting the overrun).
    @Test(arguments: [UInt64.max, UInt64.max - 10, UInt64.max - (1 << 20), (1 << 50) + 1] as [UInt64])
    func implausibleTotalRefused(total: UInt64) throws {
        var offer = WireOffer()
        offer.itemTotal = 1
        offer.topLevelNames = ["top"]
        offer.byteTotal = total
        #expect(!WarpSession.isAcceptableOffer(offer))
        let s = try Scratch()
        #expect(throws: IncomingWriter.Rejection.self) { try writer(s, count: 1, bytes: total) }
    }

    @Test func largestPlausibleTotalAccepted() throws {
        var offer = WireOffer()
        offer.itemTotal = 1
        offer.topLevelNames = ["top"]
        offer.byteTotal = 1 << 50
        #expect(WarpSession.isAcceptableOffer(offer))
        let s = try Scratch()
        let w = try writer(s, count: 1, bytes: 1 << 50)
        try w.receive(piece("top", data: Data("x".utf8)))
        #expect(try w.finish().savedItems.count == 1)
    }

    /// Every item is remembered until the stream ends, and an offer may announce 0 bytes, so
    /// payload limits do not bound it. Each empty file used to keep its whole path: over 1 KB
    /// for a 958-byte path, 12-15 GB at the 10M-item cap. Now a file costs the same whatever its
    /// path (~160 bytes measured), and the total is bounded (`trackingBudget`, 256 MiB by default).
    @Test func emptyFilesWithLongPathsCostLittleAndAreBounded() throws {
        let s = try Scratch()
        let top = String(repeating: "t", count: 200)
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 9, topLevelNames: [top], expectedCount: 20_000,
                                   offeredBytes: 0, decompress: false, overwrite: false, trackingBudget: 1 << 20)
        var folder = top
        try w.receive(piece(folder, 2))
        for letter in ["a", "b"] {
            folder += "/" + String(repeating: letter, count: 200)
            try w.receive(piece(folder, 2))
        }
        func file(_ i: Int) -> WirePiece { piece(folder + "/" + String(repeating: "f", count: 200) + "\(i)") }
        #expect(file(0).path.utf8.count > 800)
        // Five thousand of them fit in 1 MiB: they would not if each were charged its path.
        for i in 0..<5_000 { try w.receive(file(i)) }
        #expect(throws: IncomingWriter.Rejection.tooMuchToTrack(1 << 20)) {
            for i in 5_000..<6_000 { try w.receive(file(i)) }
        }
        w.abort()
    }

    /// Folders and links do keep their paths and names (the tree and their attributes need
    /// them), so they are charged by length and run out sooner.
    @Test(arguments: [ItemKind.directory, .symlink])
    func foldersAndLinksAreChargedByLength(kind: ItemKind) throws {
        let s = try Scratch()
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 9, topLevelNames: ["top"], expectedCount: 2_000,
                                   offeredBytes: 0, decompress: false, overwrite: false, trackingBudget: 1 << 20)
        try w.receive(piece("top", 2))
        let long = String(repeating: "d", count: 250)
        #expect(throws: IncomingWriter.Rejection.tooMuchToTrack(1 << 20)) {
            for i in 0..<1_000 { try w.receive(piece("top/\(long)\(i)", kind.rawValue, link: kind == .symlink ? long : "")) }
        }
        w.abort()
    }

    @Test func danglingLinkInTheDestinationIsKept() throws {
        let s = try Scratch()
        try s.dir("dest")
        try FileManager.default.createSymbolicLink(atPath: s.url("dest/report.pdf").path, withDestinationPath: "gone")
        let w = try writer(s, names: ["report.pdf"], count: 1)
        try w.receive(piece("report.pdf", data: Data("new".utf8)))
        let out = try w.finish()
        #expect(out.savedItems.map(\.lastPathComponent) == ["report (1).pdf"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/report.pdf").path) == "gone")
    }
}

/// A "/" hidden inside a grapheme cluster, and links that reach out through other links.
///
/// Swift's `Character` is a grapheme cluster, and a cluster can absorb a "/": these names hold a
/// 0x2F byte that `contains("/")`, `split(separator: "/")` and `hasPrefix("/")` do not see, while
/// the kernel splits on it. Every test here failed while `PathRules` worked on Characters, or
/// while link targets were checked without following the transfer's other links.
@Suite struct GraphemeSeparatorTests {
    static let absorbedSlashNames = [
        "../\u{301}x",   // ".." then "/" + combining acute: a climb out of the folder
        "a/\u{200D}b",   // "/" + zero-width joiner
        "a/\u{903}b",    // "/" + a spacing mark
        "a\u{600}/b",    // a prepended Arabic sign + "/"
        "/\u{301}etc",   // a leading "/" + combining acute
    ]

    /// `count` must match what a test sends if it calls finish(): a short stream drops its
    /// last item as possibly cut off.
    func writer(_ s: Scratch, names: [String] = ["top"], count: UInt64 = 50,
                dest: String = "dest") throws -> IncomingWriter {
        try IncomingWriter(destination: s.url(dest), opKey: 7, topLevelNames: names, expectedCount: count,
                           offeredBytes: 1000, decompress: false, overwrite: false)
    }

    /// Every link under `root` that resolves must resolve to somewhere under `root`.
    func expectLinksStayInside(_ root: URL) throws {
        let base = try #require(realpath(root.path, nil).map { p in defer { free(p) }; return String(cString: p) })
        let fm = FileManager.default
        for case let rel as String in fm.enumerator(atPath: root.path)! {
            let path = root.path + "/" + rel
            guard (try? fm.destinationOfSymbolicLink(atPath: path)) != nil,
                  let resolved = realpath(path, nil) else { continue }
            let target = String(cString: resolved)
            free(resolved)
            #expect(target == base || target.hasPrefix(base + "/"), "\(rel) leads to \(target)")
        }
    }

    func ls(_ s: Scratch, _ rel: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: s.url(rel).path).sorted()
    }

    @Test(arguments: absorbedSlashNames)
    func absorbedSlashIsNotAFileName(name: String) {
        #expect(name.utf8.contains(UInt8(ascii: "/")))
        #expect(!name.contains("/"))   // the Character view misses it: the reason for the fix
        #expect(!PathRules.isValidComponent(name))
    }

    @Test(arguments: absorbedSlashNames)
    func offerCheckRefusesAbsorbedSlash(name: String) {
        var offer = WireOffer()
        offer.itemTotal = 2
        offer.topLevelNames = ["fine.txt", name]
        #expect(!WarpSession.isAcceptableOffer(offer))
        offer.topLevelNames = ["fine.txt"]
        #expect(WarpSession.isAcceptableOffer(offer))
    }

    @Test(arguments: absorbedSlashNames)
    func writerRefusesAbsorbedSlashTopLevel(name: String) throws {
        let s = try Scratch()
        #expect(throws: IncomingWriter.Rejection.badTopLevelName(name)) { try writer(s, names: ["top", name]) }
    }

    @Test func offeredNameCannotLeaveTheDownloadFolder() throws {
        // The reviewer's case: once accepted, "../\u{301}x" was created beside the staging
        // folder and finish() moved it beside the download folder.
        let s = try Scratch()
        try s.dir("home/Downloads")
        let evil = "../\u{301}x"
        do {
            let w = try writer(s, names: [evil], count: 1, dest: "home/Downloads")
            try? w.receive(piece(evil, data: Data("pwn".utf8)))
            _ = try? w.finish()
        } catch {}
        #expect(try ls(s, "home") == ["Downloads"])
        #expect(try ls(s, "home/Downloads").isEmpty)
    }

    @Test(arguments: ["top/../\u{301}x", "top//\u{301}x", "top/./\u{301}x", "/\u{301}etc/x", "/\u{200D}top/x"])
    func hiddenDotAndEmptyComponentsRejected(path: String) throws {
        let s = try Scratch()
        let w = try writer(s)
        try w.receive(piece("top", 2))
        #expect(throws: IncomingWriter.Rejection.badPath(path)) { try w.receive(piece(path, data: Data("x".utf8))) }
        w.abort()
        #expect(try ls(s, "dest").isEmpty)
    }

    @Test func componentsSplitOnTheByteAndKeepTheirBytes() throws {
        let parts = try PathRules.components(of: "top/a\u{600}/b/\u{200D}c/\u{301}d")
        let expected = ["top", "a\u{600}", "b", "\u{200D}c", "\u{301}d"]
        #expect(parts.map { Array($0.utf8) } == expected.map { Array($0.utf8) })
        #expect(PathRules.linkComponents("x\u{600}//../\u{301}y/").map { Array($0.utf8) }
                == ["x\u{600}", "..", "\u{301}y"].map { Array($0.utf8) })
    }

    @Test(arguments: ["/\u{301}etc/hosts", "/\u{200D}etc/hosts", "../\u{301}x", "sub/../../\u{301}x", "d\u{600}/../.."])
    func absorbedSlashLinkTargetsSkipped(target: String) throws {
        let s = try Scratch()
        let w = try writer(s, count: 4)
        try w.receive(piece("top", 2))
        try w.receive(piece("top/d\u{600}", 2))
        try w.receive(piece("top/sub", 2))
        #expect(!PathRules.isContainedLink(target: target, at: ["top", "l"]))
        try w.receive(piece("top/l", 3, link: target))
        let out = try w.finish()
        #expect(out.warnings.contains { $0.contains("Skipped 1 link") })
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/l").path)) == nil)
    }

    @Test(arguments: ["f/..namedfork/rsrc", "f//..namedfork/rsrc", "./f/..namedfork/rsrc", "f/..NamedFork/rsrc",
                      "..namedfork/rsrc"])
    func forkLinkTargetsSkipped(target: String) throws {
        // On HFS+ the kernel resolves "f/..namedfork/rsrc" to f's resource fork, a file found in
        // no folder ("f/..namedfork" is not one), so the kernel check failed the whole transfer.
        let s = try Scratch()
        let w = try writer(s, count: 3)
        try w.receive(piece("top", 2))
        try w.receive(piece("top/f", data: Data("f".utf8)))
        #expect(!PathRules.isContainedLink(target: target, at: ["top", "l"]))
        try w.receive(piece("top/l", 3, link: target))
        let out = try w.finish()
        #expect(out.warnings == ["Skipped 1 link(s) pointing outside the transfer."])
        #expect((try? Data(contentsOf: s.url("dest/top/f"))) == Data("f".utf8))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/l").path)) == nil)
    }

    @Test func prependedSignLinkTargetIsNotContained() throws {
        // The reviewer's second case: each "dN\u{600}/.." counted as one step down, so twelve of
        // them paid for twelve "../" and the link reached /etc/hosts.
        let s = try Scratch()
        let w = try writer(s)
        try w.receive(piece("top", 2))
        var target = ""
        for i in 0..<12 {
            let d = "d\(i)\u{600}"
            try w.receive(piece("top/" + d, 2))
            target += d + "/../"
        }
        target += String(repeating: "../", count: 12) + "etc/hosts"
        #expect(!PathRules.isContainedLink(target: target, at: ["top", "link"]))
        try w.receive(piece("top/link", 3, link: target))
        let out = try w.finish()
        #expect(out.warnings.contains { $0.contains("Skipped 1 link") })
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/link").path)) == nil)
    }

    @Test func fileCannotBeWrittenThroughALinkFromTheSameTransfer() throws {
        // Before the fix: "out\u{600}/pwned" was one Character-split component under "top", the
        // link passed the lexical check (two absorbed "x\u{600}/.." steps paid for two "../"),
        // and O_NOFOLLOW guards only the last component, so the file was created in dest
        // itself, outside staging, and survived abort().
        let s = try Scratch()
        let w = try writer(s)
        try w.receive(piece("top", 2))
        try w.receive(piece("top/d\u{600}", 2))
        try w.receive(piece("top/e\u{600}", 2))
        try w.receive(piece("top/out\u{600}", 3, link: "d\u{600}/../e\u{600}/../../.."))
        #expect(throws: IncomingWriter.Rejection.parentMissing("top/out\u{600}/pwned")) {
            try w.receive(piece("top/out\u{600}/pwned", data: Data("pwn".utf8)))
        }
        w.abort()
        #expect(try ls(s, "dest").isEmpty)
        #expect(try ls(s, "") == ["dest"])
    }

    @Test func linksDoNotExistWhileTheStreamRuns() throws {
        let s = try Scratch()
        let w = try writer(s, count: 2)
        try w.receive(piece("top", 2))
        try w.receive(piece("top/l", 3, link: "."))
        let staged = try #require(try ls(s, "dest").first)
        #expect(try ls(s, "dest/\(staged)/top").isEmpty)
        _ = try w.finish()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/l").path) == ".")
    }

    @Test(arguments: ["up", "UP"], [false, true])
    func linkThroughAnotherLinkCannotClimbOut(name: String, escapingLinkFirst: Bool) throws {
        // top/d/up -> ".." is fine on its own (it is top). But then "up/../../x" from top/d is
        // top/x on paper and a sibling of top on disk: ".." climbs from where "up" points.
        // "UP" is the same name on a case-insensitive volume and must not slip past either.
        let s = try Scratch()
        let w = try writer(s, count: 4)
        try w.receive(piece("top", 2))
        try w.receive(piece("top/d", 2))
        #expect(PathRules.isContainedLink(target: "up/../../x", at: ["top", "d", "l"]))
        let frames = [piece("top/d/" + name, 3, link: ".."), piece("top/d/l", 3, link: "up/../../x")]
        for f in escapingLinkFirst ? frames.reversed() : frames { try w.receive(f) }
        let out = try w.finish()
        #expect(out.warnings.contains { $0.contains("Skipped 1 link") })
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/d/" + name).path) == "..")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/d/l").path)) == nil)
    }

    @Test func linksThroughLinksInsideTheItemStillWork() throws {
        // A framework bundle: Headers -> Versions/Current/Headers arrives before Current -> A.
        let s = try Scratch()
        let w = try writer(s, names: ["Kit.framework"], count: 8)
        let k = "Kit.framework"
        for p in [piece(k, 2), piece(k + "/Headers", 3, link: "Versions/Current/Headers"),
                  piece(k + "/Versions", 2), piece(k + "/Versions/A", 2), piece(k + "/Versions/A/Headers", 2),
                  piece(k + "/Versions/A/Headers/again.h", 3, link: "../../Current/Headers/kit.h"),
                  piece(k + "/Versions/A/Headers/kit.h", data: Data("int x;".utf8)),
                  piece(k + "/Versions/Current", 3, link: "A")] {
            try w.receive(p)
        }
        let out = try w.finish()
        #expect(out.warnings.isEmpty)
        #expect(try String(contentsOf: s.url("dest/\(k)/Headers/kit.h"), encoding: .utf8) == "int x;")
        #expect(try String(contentsOf: s.url("dest/\(k)/Headers/again.h"), encoding: .utf8) == "int x;")
        try expectLinksStayInside(s.url("dest/\(k)"))
    }

    /// The red team's case. `x` is skipped (on paper its target climbs out of `top`) but stayed
    /// in the tree, so `esc` was judged by following it to top/d/a1 and passed. On disk there is
    /// no `x`, and a case-insensitive volume resolves the name to the created `X -> ..`, i.e.
    /// `top`: `esc` then led two levels above the item. Chained further, links reached
    /// ../../../../etc/hosts or ~/.ssh with nothing but "..".
    ///
    /// Two rules stop it, and each is pinned on its own: with the twin, `x` and `X` fold
    /// together, so neither name is followed; without it, `x` is simply not in the tree.
    @Test(arguments: [true, false])
    func skippedLinkIsNotFollowedInPlaceOfItsCaseTwin(withTwin: Bool) throws {
        let s = try Scratch()
        try s.write("victim", Data("secret".utf8))   // where esc would have led: dest/top/d -> top -> dest -> here
        var frames = [piece("top", 2), piece("top/d", 2), piece("top/d/a1", 2), piece("top/d/a1/a2", 2),
                      piece("top/d/a1/a2/a3", 2), piece("top/d/a1/a2/a3/a4", 2),
                      piece("top/d/down", 3, link: "a1/a2/a3/a4"),
                      piece("top/d/x", 3, link: "down/../../.."),
                      piece("top/d/esc", 3, link: "x/../../victim")]
        if withTwin { frames.insert(piece("top/d/X", 3, link: ".."), at: 6) }
        let w = try writer(s, count: UInt64(frames.count))
        for f in frames { try w.receive(f) }
        let out = try w.finish()
        #expect(out.warnings.contains { $0.contains("Skipped 2 link") })
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/d/down").path) == "a1/a2/a3/a4")
        // Listed, not looked up: on a case-insensitive volume "top/d/x" finds X.
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest/top/d").path).sorted()
                == (withTwin ? ["X", "a1", "down"] : ["a1", "down"]))
        if withTwin {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/d/X").path) == "..")
        }
        try expectLinksStayInside(s.url("dest/top"))
    }

    /// `l` is judged first, by following `x` to top/d/a1/a2; then the budget runs out and `x` is
    /// skipped. `l`'s verdict rested on a link that will not exist, so it must be judged again
    /// against a tree where `x` is unknown, not kept: made, it would lead through whatever the
    /// volume finds under that name.
    @Test func linkJudgedThroughALinkSkippedLaterIsJudgedAgain() throws {
        let s = try Scratch()
        let frames = [piece("top", 2), piece("top/d", 2), piece("top/d/a1", 2), piece("top/d/a1/a2", 2),
                      piece("top/d/l", 3, link: "x/../../y"),   // 6 steps
                      piece("top/d/x", 3, link: "a1/a2")]       // 2 steps: one too many
        // A budget of n allows n - 1 steps.
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 7, topLevelNames: ["top"],
                                   expectedCount: UInt64(frames.count), offeredBytes: 1000,
                                   decompress: false, overwrite: false, linkBudget: 8)
        for f in frames { try w.receive(f) }
        let out = try w.finish()
        #expect(out.warnings.contains { $0.contains("Skipped 2 link") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest/top/d").path) == ["a1"])
    }

    /// A skipped link does not exist, so its name is as unknown to later links as it is on disk:
    /// `l` only descends through it and is kept (dangling, harmlessly). While the skipped link
    /// stayed in the tree, `l` was judged by its target instead.
    @Test func skippedLinkNameIsUnknownToLaterLinks() throws {
        let s = try Scratch()
        let frames = [piece("top", 2), piece("top/d", 2),
                      piece("top/d/w", 3, link: ".."),
                      piece("top/d/x", 3, link: "w/../../d"),   // inside on paper, but climbs out of top
                      piece("top/d/l", 3, link: "x/inner")]
        let w = try writer(s, count: UInt64(frames.count))
        for f in frames { try w.receive(f) }
        let out = try w.finish()
        #expect(out.warnings.contains { $0.contains("Skipped 1 link") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("dest/top/d").path).sorted() == ["l", "w"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/top/d/l").path) == "x/inner")
    }

    /// The walk follows a name only when it is an entry byte for byte and nothing else in the
    /// folder folds to it. A volume may resolve looser matches, but only to a sibling, so such
    /// names are unknown: descended into, never climbed out of.
    @Test func treeFollowsOnlyExactUnambiguousNames() {
        var tree = ReceivedTree()
        let top = tree.addDirectory("top", in: ReceivedTree.root)
        let d = tree.addDirectory("d", in: top)
        _ = tree.addDirectory("a", in: d)
        tree.addLink("deep", target: "a", in: d)
        tree.addLink("caf\u{E9}", target: "a", in: d)
        func inside(_ target: String) -> Bool {
            var budget = ReceivedTree.resolutionBudget
            return tree.staysInside(target: target, from: d, budget: &budget)
        }
        #expect(inside("deep/../.."))                // a, then d, then top
        #expect(!inside("DEEP/../.."))               // matches only by case
        #expect(inside("caf\u{E9}/../.."))
        #expect(!inside("cafe\u{301}/../.."))        // matches only by normalization
        #expect(inside("DEEP/x"))                    // unknown names may still be descended into
        _ = tree.addDirectory("Deep", in: d)         // now two names fold together
        #expect(!inside("deep/../.."))
        #expect(!inside("Deep/../.."))
    }

    /// The kernel's own verdict on links that exist (the check behind the tree).
    @Test func kernelCheckJudgesWhereLinksReallyLead() throws {
        let s = try Scratch()
        try Self.judgeLinks(under: s.root)
    }

    /// Links made in item/d, their targets, and whether the kernel check must find them inside
    /// "item" (item 1). Beside "item" are "outside" (in no item), "other" (item 2) and "top.txt"
    /// (a file in no item); "outside/back" and "item/d/alien" are links the stream did not make.
    static let kernelCases: [(String, String, Bool)] = [
        ("up", "..", true),
        ("file", "f", true),                            // an empty file
        ("self", ".", true),
        ("out", "../../outside", false),                // exists, but was not made by the stream
        ("via", "up/../outside", false),                // through another link
        ("neighbour", "../../other", false),            // made, but in another item
        ("missing", "sub/gone/x", true),                // dangles below the item
        ("strays", "../../outside/gone", false),        // dangles, but outside the item
        ("climb", "gone/../../..", false),              // dangles, but would climb once "gone" exists
        ("loop", "loop", true),                         // loops in place
        ("full", "full.txt", true),                     // a file written in three chunks
        ("sibling", "../sib/s.txt", true),              // a file in a sibling folder
        ("chain", "file", true),                        // a link to a link to a file
        ("chain2", "chain", true),
        ("down", "sub", true),
        ("through", "down/inner.txt", true),            // a file through a link to a folder
        ("under", "full.txt/x", true),                  // dangles below a file of the item
        ("outfile", "../../outside/o.txt", false),      // a file the stream did not make
        ("viafile", "up/../outside/o.txt", false),
        ("neighbourfile", "../../other/x.txt", false),  // a file of another item
        ("toplevel", "../../top.txt", false),           // a file in no item
        ("stranger", "../../outside/back", false),      // out, and back in through a link not made by the stream
        ("impostor", "alien", false),                   // through a link not made by the stream, in the item
    ]

    /// Builds that tree under `root` as the writer does (data in chunks, then attributes, then
    /// closed; the links last), measures `Made` as the writer does after its last link, then
    /// rewrites every file's directory entry, which on FAT32 and exFAT gives an empty file
    /// another number, and checks every verdict.
    static func judgeLinks(under root: URL) throws {
        let base = root.path
        for d in ["item", "item/d", "item/d/sub", "item/sib", "outside", "other"] {
            try #require(mkdir(base + "/" + d, 0o755) == 0, "\(d)")
        }
        let files: [(String, [String])] = [
            ("item/d/f", []), ("item/d/full.txt", ["ab", "cd", "ef"]), ("item/sib/s.txt", ["sib"]),
            ("item/d/sub/inner.txt", ["in"]), ("outside/o.txt", ["o"]), ("other/x.txt", ["x"]), ("top.txt", ["top"]),
        ]
        for (path, chunks) in files {
            let fd = open(base + "/" + path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            try #require(fd >= 0, "\(path)")
            for c in chunks { _ = c.withCString { write(fd, $0, strlen($0)) } }
            _ = fchmod(fd, 0o644)
            let t = [timespec(tv_sec: 1_000_000, tv_nsec: 0), timespec(tv_sec: 1_000_000, tv_nsec: 0)]
            _ = futimens(fd, t)
            close(fd)
        }
        try #require(symlink("../item/d/full.txt", base + "/outside/back") == 0)
        try #require(symlink("../../outside/o.txt", base + "/item/d/alien") == 0)
        for (name, target, _) in kernelCases {
            try #require(symlink(target, base + "/item/d/" + name) == 0, "\(name)")
        }
        func identity(_ rel: String) throws -> Inode {
            var st = stat()
            try #require(lstat(base + "/" + rel, &st) == 0, "\(rel)")
            return Inode(st)
        }
        var made = IncomingWriter.Made()
        for d in ["item", "item/d", "item/d/sub", "item/sib"] { made.folders[try identity(d)] = 1 }
        made.folders[try identity("other")] = 2
        for (name, _, _) in kernelCases { made.links[try identity("item/d/" + name)] = 1 }
        for (path, _) in files {
            let t = [timespec(tv_sec: 2_000_000, tv_nsec: 0), timespec(tv_sec: 2_000_000, tv_nsec: 0)]
            try #require(utimensat(AT_FDCWD, base + "/" + path, t, 0) == 0, "\(path)")
        }
        let fd = open(base + "/item/d", O_RDONLY | O_DIRECTORY)
        try #require(fd >= 0)
        defer { close(fd) }
        for (name, target, expected) in kernelCases {
            let ok = IncomingWriter.linkStaysInside(parentFD: fd, leaf: try IncomingWriter.fsPath(name),
                                                    target: target, item: 1, made: made)
            #expect(ok == expected, "\(name) -> \(target)")
        }
    }

    @Test func txtKeyEndsAtTheFirstEqualsByte() {
        func record(_ entries: [String]) -> [UInt8] {
            entries.flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
        }
        let fields = DNSSDDiscovery.parseTXT(record(["hostname=\u{301}box", "auth-port=42001", "flag", "hostname=late"]))
        #expect(fields["hostname"].map { Array($0.utf8) } == Array("\u{301}box".utf8))
        #expect(fields["auth-port"] == "42001")
        #expect(fields["flag"] == "")
        #expect(fields.count == 3)
    }

    @Test func uniqueNamesStayValid() {
        #expect(PathRules.uniqueName(for: "report.pdf", attempt: 1) == "report (1).pdf")
        #expect(PathRules.uniqueName(for: ".bashrc", attempt: 2) == ".bashrc (2)")
        #expect(PathRules.uniqueName(for: "a b.t x", attempt: 1) == "a b.t x (1)")
        #expect(PathRules.uniqueName(for: "..x", attempt: 1) == "..x (1)")
        #expect(PathRules.uniqueName(for: "x.", attempt: 1) == "x. (1)")
        let long = String(repeating: "a", count: 250) + ".txt"
        let u = PathRules.uniqueName(for: long, attempt: 3)
        #expect(u.hasSuffix(" (3).txt"))
        #expect(u.utf8.count == 255)
        #expect(PathRules.isValidComponent(u))
    }
}

/// The symlink record macOS keeps as an ordinary file on FAT32, exFAT and SMB volumes (see
/// `XSymRecord`): "XSym\n", a four-digit length, the target's MD5, the target, space padding.
func xsymRecord(_ target: String) -> Data {
    let t = Data(target.utf8)
    let md5 = Insecure.MD5.hash(data: t).map { String(format: "%02x", $0) }.joined()
    var d = Data("XSym\n".utf8) + Data(String(format: "%04d\n", t.count).utf8) + Data((md5 + "\n").utf8)
        + t + Data("\n".utf8)
    d += Data(repeating: UInt8(ascii: " "), count: 1067 - d.count)
    return d
}

/// Files whose bytes are a link record. On FAT32 and exFAT (and probably SMB shares) macOS
/// decides from the content that such a file is a link, so these were saved as plain files and,
/// after a remount, were links to /etc, /etc/hosts and a file beside the download folder; none
/// of the link checks ever saw them.
@Suite struct XSymRecordTests {
    static let names = ["Photos", "readme.txt"]

    /// The red team's frames, plus two near misses that are not records and must be kept.
    /// Each file arrives in `chunk`-byte frames, compressed or not.
    static func frames(chunk: Int, compress: Bool) throws -> [WirePiece] {
        let files: [(String, Data)] = [
            ("Photos/IMG_0001.jpg", xsymRecord("../../victim/secret")),
            ("Photos/near1.bin", Data(xsymRecord("/etc").dropLast())),                  // 1066 bytes
            ("Photos/near2.bin", Data("xsym".utf8) + Data(xsymRecord("/etc").dropFirst(4))),  // not the magic
            ("Photos/notes.txt", xsymRecord("/etc/hosts")),
            ("readme.txt", xsymRecord("/etc")),
        ]
        var out = [piece("Photos", 2)]
        for (path, data) in files {
            for start in stride(from: 0, to: data.count, by: chunk) {
                let part = data[start..<min(data.count, start + chunk)]
                out.append(piece(path, data: compress ? try Zlib.compress(Data(part)) : Data(part)))
            }
        }
        return out
    }

    static func receive(into dest: URL, chunk: Int = 1067, compress: Bool = false) throws -> IncomingWriter.Outcome {
        let w = try IncomingWriter(destination: dest, opKey: 1, topLevelNames: names, expectedCount: 6,
                                   offeredBytes: 5 * 1067, decompress: compress, overwrite: false)
        for f in try frames(chunk: chunk, compress: compress) { try w.receive(f) }
        return try w.finish()
    }

    static func ls(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    @Test(arguments: [1, 3, 1067], [false, true])
    func filesHoldingALinkRecordAreDropped(chunk: Int, compress: Bool) throws {
        let s = try Scratch()
        let out = try Self.receive(into: s.url("dest"), chunk: chunk, compress: compress)
        #expect(out.savedItems.map(\.lastPathComponent) == ["Photos"])
        #expect(out.warnings.contains { $0.contains("Skipped 3 file(s)") })
        #expect(try Self.ls(s.url("dest")) == ["Photos"])
        #expect(try Self.ls(s.url("dest/Photos")) == ["near1.bin", "near2.bin"])
        #expect(try Data(contentsOf: s.url("dest/Photos/near1.bin")) == Data(xsymRecord("/etc").dropLast()))
    }

    static func hdiutil(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args + ["-quiet"]
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0, "hdiutil \(args.joined(separator: " "))")
    }

    /// Runs `write` against the folder "dest" on a fresh volume of `fileSystem`, then remounts
    /// the volume (that is when a record turns into a link) and runs `check` on "dest".
    static func onRemountedVolume(_ fileSystem: String, write: (URL) throws -> Void,
                                  check: (URL) throws -> Void) throws {
        let s = try Scratch()
        let image = s.url("volume.dmg").path, mount = s.url("mnt")
        try hdiutil(["create", "-size", "8m", "-fs", fileSystem, "-volname", "WCXSYM", "-o", image])
        try s.dir("mnt")
        try hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path])
        var attached = true
        defer { if attached { _ = try? hdiutil(["detach", mount.path, "-force"]) } }
        let dest = mount.appendingPathComponent("dest")
        try write(dest)
        try hdiutil(["detach", mount.path])
        attached = false
        try hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path])
        attached = true
        try check(dest)
    }

    /// No entry under `dest`, however deep, is a link. Walks with descriptors: the entries a
    /// peer can make reach past `PATH_MAX` under the folder's own path.
    static func expectNoLinks(under dest: URL) {
        func walk(_ fd: Int32, _ path: String) {
            guard let dir = fdopendir(openat(fd, ".", O_RDONLY | O_DIRECTORY)) else { return }
            defer { closedir(dir) }
            var names: [String] = []
            while let e = readdir(dir) {
                let name = withUnsafeBytes(of: e.pointee.d_name) { String(decoding: $0.prefix(Int(e.pointee.d_namlen)), as: UTF8.self) }
                if name != ".", name != ".." { names.append(name) }
            }
            for name in names {
                var st = stat()
                guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                #expect(st.st_mode & S_IFMT != S_IFLNK, "\(path)/\(name) is a link")
                if st.st_mode & S_IFMT == S_IFDIR {
                    let sub = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    if sub >= 0 { walk(sub, path + "/" + name); close(sub) }
                }
            }
        }
        let fd = open(dest.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return }
        walk(fd, "")
        close(fd)
    }

    /// The same frames on real FAT and exFAT volumes, looked at after a remount: that is when
    /// such a file turns into a link.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: ["MS-DOS", "ExFAT"])
    func noLinkAppearsOnAFATVolume(fileSystem: String) throws {
        try Self.onRemountedVolume(fileSystem, write: { (dest: URL) throws in
            let out = try Self.receive(into: dest)
            #expect(out.savedItems.map(\.lastPathComponent) == ["Photos"])
        }, check: { (dest: URL) throws in
            #expect(try Self.ls(dest) == ["Photos"])
            #expect(try Self.ls(dest.appendingPathComponent("Photos")) == ["near1.bin", "near2.bin"])
            Self.expectNoLinks(under: dest)
        })
    }

    /// An item deep enough to pass `PATH_MAX` under the download folder, then a link record
    /// still being written when the stream broke off. abort() closed the record without the
    /// check closeCurrent() makes, then removed the staging folder with `FileManager.removeItem`,
    /// which stopped at the first entry past `PATH_MAX`: the hidden folder stayed, with the
    /// peer's files and the record in it, and on FAT and exFAT the record was a link to /etc
    /// after a remount. Both orders: the deep entry before the record, and the record deep.
    static func streamBrokenOffInARecord(into dest: URL, recordDeep: Bool) throws {
        let w = try IncomingWriter(destination: dest, opKey: 4, topLevelNames: ["b"], expectedCount: 100,
                                   offeredBytes: 1 << 20, decompress: false, overwrite: false)
        if recordDeep {
            try sendDeepItem("b", to: w, data: xsymRecord("/etc"))
        } else {
            try sendDeepItem("b", to: w, data: Data("deep".utf8))
            try w.receive(piece("b/Photos.jpg", data: xsymRecord("/etc")))
        }
        w.abort()   // what a transport error or a stop leads to
    }

    @Test(arguments: [false, true])
    func abortRemovesEverythingHoweverDeep(recordDeep: Bool) throws {
        let s = try Scratch()
        try s.write("dest/keep.txt", Data("keep".utf8))
        try Self.streamBrokenOffInARecord(into: s.url("dest"), recordDeep: recordDeep)
        #expect(try Self.ls(s.url("dest")) == ["keep.txt"])
    }

    /// abort() drops the file still being written by itself, first: a link record there goes
    /// even when the rest of the staging folder cannot be removed (here its folder is made
    /// unreadable, which no peer can do, standing in for whatever might stop the removal).
    @Test func abortDropsARecordInProgressWhateverElseStays() throws {
        let s = try Scratch()
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 8, topLevelNames: ["b"], expectedCount: 10,
                                   offeredBytes: 1 << 20, decompress: false, overwrite: false)
        try w.receive(piece("b", 2))
        try w.receive(piece("b/Photos.jpg", data: xsymRecord("/etc")))
        let staging = w.staging
        try #require(chmod(staging.path, 0o300) == 0)
        w.abort()
        try #require(chmod(staging.path, 0o700) == 0)
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("b/Photos.jpg").path))
        try? FileManager.default.removeItem(at: staging)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: ["MS-DOS", "ExFAT"], [false, true])
    func abortLeavesNoLinkOnAFATVolume(fileSystem: String, recordDeep: Bool) throws {
        try Self.onRemountedVolume(fileSystem, write: { (dest: URL) throws in
            try Self.streamBrokenOffInARecord(into: dest, recordDeep: recordDeep)
        }, check: { (dest: URL) throws in
            #expect(try Self.ls(dest) == [])
            Self.expectNoLinks(under: dest)
        })
    }
}

/// Free space is read afresh for every offer, and wherever the folder will be. Serialized: one
/// test writes 64 MiB, which the other would see.
@Suite(.serialized) struct FreeSpaceTests {
    /// `URL` caches resource values, and off the main run loop never drops them: the session
    /// read its download folder's free space once and reused it for every later offer, so
    /// auto-accepted offers one after another could fill the volume past the reserve.
    @Test func everyReadingIsFresh() throws {
        let s = try Scratch()
        let folder = s.root
        let before = try #require(FreeSpace.available(at: folder))
        let file = s.url("filler.bin")
        try Data(repeating: 0xA5, count: 64 << 20).write(to: file)
        let fd = open(file.path, O_RDONLY)
        _ = fsync(fd)
        close(fd)
        let after = try #require(FreeSpace.available(at: folder))
        #expect(before > after && before - after >= 32 << 20, "before \(before >> 20) MiB, after \(after >> 20) MiB")
    }

    /// A folder that does not exist yet (the CLI's default before its first transfer) could not
    /// be measured, and the check was skipped. It is measured where it will be created.
    @Test func aFolderNotYetMadeIsMeasuredWhereItWillBe() throws {
        let s = try Scratch()
        let missing = s.url("not/made/yet")
        let there = try #require(FreeSpace.available(at: missing))
        let parent = try #require(FreeSpace.available(at: s.root))
        #expect(max(there, parent) - min(there, parent) < 1 << 30, "the same volume")
        #expect(!FileManager.default.fileExists(atPath: s.url("not").path))
    }

    /// The download folder is a link to another volume (~/Downloads moved to an external disk,
    /// or `warp --dir` given a link). Resource values describe the volume the link itself is on,
    /// so the startup disk was measured while the files went to the other one, and its reserve
    /// was not kept. The same for a folder not yet made under such a link (the CLI's default).
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")))
    func aLinkedFolderIsMeasuredWhereItLeads() throws {
        let s = try Scratch()
        let image = s.url("small.dmg").path, mount = s.url("mnt")
        try XSymRecordTests.hdiutil(["create", "-size", "16m", "-fs", "APFS", "-volname", "WCFREE", "-o", image])
        try s.dir("mnt")
        try XSymRecordTests.hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path])
        defer { _ = try? XSymRecordTests.hdiutil(["detach", mount.path, "-force"]) }
        let link = s.url("Downloads")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: mount)

        let direct = try #require(FreeSpace.available(at: mount))
        #expect(direct < 16 << 20)
        for url in [link, link.appendingPathComponent("warp")] {
            let measured = try #require(FreeSpace.available(at: url))
            #expect(max(measured, direct) - min(measured, direct) < 1 << 20, "\(url.lastPathComponent): \(measured) vs \(direct)")
        }
    }
}

/// File names travel precomposed (NFC), the form Linux peers send and compare byte for byte.
/// Swift's `==` treats NFC and NFD spellings as equal, so these tests compare UTF-8 bytes.
@Suite struct UnicodeNameTests {
    static let dir = "caf\u{E9}"                 // café
    static let file = "\u{D6}l\u{E7}\u{FC}.txt"  // Ölçü.txt
    static let sub = "na\u{EF}ve"                // naïve
    static let leaf = "\u{FC}.bin"               // ü.bin

    static func hex(_ s: String) -> String { s.utf8.map { String(format: "%02x", $0) }.joined(separator: " ") }

    /// src/café/{Ölçü.txt, naïve/ü.bin, link -> naïve/ü.bin} and src/Ölçü.txt, every name and
    /// the link target stored in the requested form. POSIX calls store the bytes as given;
    /// Foundation would decompose every name on the way down.
    static func makeTree(_ s: Scratch, decomposed: Bool) throws {
        func n(_ name: String) -> String { decomposed ? name.decomposedStringWithCanonicalMapping : name }
        let src = s.root.path + "/src", top = src + "/" + n(dir)
        for d in [src, top, top + "/" + n(sub)] { try #require(mkdir(d, 0o755) == 0) }
        for (path, body) in [(top + "/" + n(file), "x"), (top + "/" + n(sub) + "/" + n(leaf), "leaf"),
                             (src + "/" + n(file), "solo")] {
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            try #require(fd >= 0)
            _ = body.withCString { write(fd, $0, strlen($0)) }
            close(fd)
        }
        try #require(symlink(n(sub) + "/" + n(leaf), top + "/link") == 0)
        // The fixture really is in the intended form on disk.
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: top).map(hex).sorted()
        try #require(onDisk == ["link", n(file), n(sub)].map(hex).sorted())
    }

    @Test(arguments: [false, true])
    func wireNamesArePrecomposed(decomposedOnDisk: Bool) async throws {
        let s = try Scratch()
        try Self.makeTree(s, decomposed: decomposedOnDisk)
        // URLs as the apps receive them; Foundation hands these over decomposed either way.
        let plan = try OutgoingPlan.build(urls: [s.url("src/" + Self.dir), s.url("src/" + Self.file)])

        let d = Self.dir, sub = Self.dir + "/" + Self.sub
        let expected = [d, d + "/link", sub, sub + "/" + Self.leaf, d + "/" + Self.file, Self.file]
        #expect(plan.topLevelNames.map(Self.hex) == [d, Self.file].map(Self.hex))
        #expect(plan.items.map { Self.hex($0.relativePath) } == expected.map(Self.hex))

        let frames = try await pieces(plan, block: 1024)
        #expect(frames.map { Self.hex($0.path) } == expected.map(Self.hex))
        #expect(frames.first { $0.kind == 3 }.map { Self.hex($0.linkTarget) } == Self.hex(Self.sub + "/" + Self.leaf))
        // Upstream's receiver check, which is a plain prefix test on code points.
        for f in frames {
            #expect(plan.topLevelNames.contains { Array(f.path.utf8).starts(with: Array($0.utf8)) })
        }

        let w = try IncomingWriter(destination: s.url("dest"), opKey: 1, topLevelNames: plan.topLevelNames,
                                   expectedCount: plan.itemCount, offeredBytes: plan.announcedBytes,
                                   decompress: false, overwrite: false)
        for f in frames { try w.receive(f) }
        #expect(try w.finish().warnings.isEmpty)
        #expect(try String(contentsOf: s.url("dest/\(d)/link"), encoding: .utf8) == "leaf")
        #expect(try String(contentsOf: s.url("dest/" + Self.file), encoding: .utf8) == "solo")
    }

    @Test func singleItemNameIsPrecomposed() throws {
        let s = try Scratch()
        try Self.makeTree(s, decomposed: false)
        let plan = try OutgoingPlan.build(urls: [s.url("src/" + Self.file)])
        // `title` is what the offer carries as the single item's name. Before the fix this was
        // 4f cc 88 6c 63 cc a7 75 cc 88 2e 74 78 74, as seen arriving on Linux.
        #expect(Self.hex(plan.title) == "c3 96 6c c3 a7 c3 bc 2e 74 78 74")
        #expect(plan.topLevelNames.map(Self.hex) == [Self.hex(Self.file)])
    }

    // The receiver deliberately does not normalize: Swift compares and hashes strings by
    // canonical equivalence, so its checks already treat both spellings as one name.

    @Test func receiverMatchesNamesAcrossForms() throws {
        // An NFC offer whose chunk paths are NFD (or the other way round) is still one item.
        let s = try Scratch()
        let nfd = Self.dir.decomposedStringWithCanonicalMapping
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 2, topLevelNames: [Self.dir],
                                   expectedCount: 2, offeredBytes: 10, decompress: false, overwrite: false)
        try w.receive(piece(nfd, 2))
        try w.receive(piece(nfd + "/" + Self.file, data: Data("x".utf8)))
        let out = try w.finish()
        #expect(out.savedItems.count == 1)
        #expect(out.warnings.isEmpty)
        #expect(try String(contentsOf: s.url("dest/\(Self.dir)/\(Self.file)"), encoding: .utf8) == "x")
    }

    @Test func otherSpellingOfASentPathIsADuplicate() throws {
        let s = try Scratch()
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 3, topLevelNames: [Self.file, "b"],
                                   expectedCount: 3, offeredBytes: 10, decompress: false, overwrite: false)
        try w.receive(piece(Self.file))
        try w.receive(piece("b"))
        #expect(throws: IncomingWriter.Rejection.duplicatePath(Self.file)) {
            try w.receive(piece(Self.file.decomposedStringWithCanonicalMapping))
        }
        w.abort()
    }
}

/// A top-level frame that creates nothing (a top-level link, which is always skipped, or a file
/// dropped as a link record) left its spelling behind, and finish() reached another item through
/// it. On a volume that folds names that spelling finds the item whose name folds the same: "k"
/// finds the Kelvin sign's item, "ａ" the fullwidth "Ａ". On case-insensitive APFS the item was
/// saved under the other name, or discarded as the incomplete one; on exFAT the rename left the
/// folder's clusters cross-linked, failed, and abort() could not remove the staging folder. Each
/// item is now reached only by the spelling it was created under.
@Suite(.serialized) struct FoldedNameTests {
    /// How the folded spelling arrives, that spelling, and the real item's name.
    static let cases: [(how: String, alias: String, made: String)] = [
        ("link", "k", "\u{212A}"), ("link", "\u{FF41}", "\u{FF21}"),
        ("record", "k", "\u{212A}"), ("record", "\u{FF41}", "\u{FF21}"),
        ("trailing link", "k", "\u{212A}"), ("trailing link", "\u{FF41}", "\u{FF21}"),
    ]

    /// Receives `made` (a folder holding a file and a folder) beside `alias`, which creates
    /// nothing: before it, as a top-level link or a link record, or after it, as a top-level
    /// link in a stream that stops early. Returns what finish() threw, after an abort().
    static func receive(into dest: URL, how: String, alias: String, made: String) throws -> (any Error)? {
        let trailing = how == "trailing link"
        let w = try IncomingWriter(destination: dest, opKey: 9, topLevelNames: trailing ? [made, alias] : [alias, made],
                                   expectedCount: trailing ? 10 : 4, offeredBytes: 2000, decompress: false,
                                   overwrite: false)
        if how == "link" { try w.receive(piece(alias, 3, link: "whatever")) }
        if how == "record" { try w.receive(piece(alias, data: xsymRecord("/etc"))) }
        try w.receive(piece(made, 2))
        try w.receive(piece(made + "/photo.jpg", data: Data("jpeg".utf8)))
        try w.receive(piece(made + "/sub", 2))
        if trailing { try w.receive(piece(alias, 3, link: "whatever")) }
        do {
            let out = try w.finish()
            #expect(out.savedItems.map(\.lastPathComponent) == [made], "\(how) \(alias)")
            return nil
        } catch {
            w.abort()   // what runReceive does
            return error
        }
    }

    /// What is in `dir`, AppleDouble files ("._x", which FAT and exFAT hold) aside.
    static func names(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix("._") }
    }

    static func run(_ tool: String, _ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// `fsck_exfat -n` on the exFAT volume in `image`, which must be detached: true when clean.
    static func exFATIsConsistent(_ image: String) throws -> Bool {
        let (_, listing) = try run("/usr/bin/hdiutil", ["attach", "-nomount", image])
        // "/dev/disk7  GUID_partition_scheme", "/dev/disk7s1  Microsoft Basic Data", among warnings.
        let devices = listing.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0.hasPrefix("/dev/disk") }
        guard let whole = devices.min(by: { $0.count < $1.count }) else { return false }
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", whole]) }
        guard let volume = devices.first(where: { $0.hasPrefix(whole + "s") }) else { return false }
        let (code, report) = try run("/sbin/fsck_exfat", ["-n", volume.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")])
        if code != 0 { print(report) }
        return code == 0
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: ["APFS", "ExFAT"])
    func eachItemIsReachedOnlyByItsOwnName(fileSystem: String) throws {
        let s = try Scratch()
        let image = s.url("volume.dmg").path, mount = s.url("mnt")
        try XSymRecordTests.hdiutil(["create", "-size", "16m", "-fs", fileSystem, "-volname", "WCFOLD", "-o", image])
        try s.dir("mnt")
        try XSymRecordTests.hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path])
        var attached = true
        defer { if attached { _ = try? XSymRecordTests.hdiutil(["detach", mount.path, "-force"]) } }
        for (i, c) in Self.cases.enumerated() {
            let dest = mount.appendingPathComponent("d\(i)")
            let failure = try Self.receive(into: dest, how: c.how, alias: c.alias, made: c.made)
            #expect(failure == nil, "\(c.how) \(c.alias): \(failure.map { "\($0)" } ?? "")")
            #expect(Self.names(in: dest) == [c.made], "\(c.how) \(c.alias)")
            let photo = dest.appendingPathComponent(c.made).appendingPathComponent("photo.jpg")
            #expect((try? Data(contentsOf: photo)) == Data("jpeg".utf8), "\(c.how) \(c.alias)")
        }
        try XSymRecordTests.hdiutil(["detach", mount.path])
        attached = false
        if fileSystem == "ExFAT" { #expect(try Self.exFATIsConsistent(image)) }
    }

    /// The user's item, and the name an offer gives it: folded spellings, then the same one.
    static let overwriteCases: [(existing: String, offered: String)] = [
        ("\u{212A}", "k"), ("\u{FF21}", "\u{FF41}"), ("k", "\u{212A}"), ("Work", "Work"), ("\u{212A}", "\u{212A}"),
    ]

    /// The same, in the download folder: with overwrite on, the user's own item was moved to the
    /// Trash through the offered spelling, which a volume that folds names resolves to it. On
    /// exFAT that left the volume inconsistent and the trashed folder empty: the user agreed to
    /// send "\u{212A}" to the Trash and lost the thesis in it. It is now moved by its own spelling.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: ["APFS", "ExFAT"])
    func overwriteMovesTheUsersItemOnlyByItsOwnName(fileSystem: String) throws {
        let s = try Scratch()
        let image = s.url("volume.dmg").path, mount = s.url("mnt")
        try XSymRecordTests.hdiutil(["create", "-size", "16m", "-fs", fileSystem, "-volname", "WCOVER", "-o", image])
        try s.dir("mnt")
        try XSymRecordTests.hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path])
        var attached = true
        defer { if attached { _ = try? XSymRecordTests.hdiutil(["detach", mount.path, "-force"]) } }
        // Beside the download folders, under the same names: never to be touched.
        let decoys = mount.appendingPathComponent("beside")
        for c in Self.overwriteCases {
            try FileManager.default.createDirectory(atPath: decoys.path + "/" + c.existing, withIntermediateDirectories: true)
            try Data("decoy".utf8).write(to: decoys.appendingPathComponent(c.existing + "/decoy.txt"))
        }
        for (i, c) in Self.overwriteCases.enumerated() {
            let dest = mount.appendingPathComponent("beside/d\(i)")
            // Made with the exact bytes given: Foundation would decompose them, not fold them,
            // but this keeps the user's spelling beyond doubt.
            try #require(mkdir(dest.path, 0o755) == 0 && mkdir(dest.path + "/" + c.existing, 0o755) == 0)
            try Data("the user's thesis".utf8).write(to: dest.appendingPathComponent(c.existing + "/thesis.docx"))
            let w = try IncomingWriter(destination: dest, opKey: 11, topLevelNames: [c.offered], expectedCount: 2,
                                       offeredBytes: 100, decompress: false, overwrite: true)
            try w.receive(piece(c.offered, 2))
            try w.receive(piece(c.offered + "/photo.jpg", data: Data("jpeg".utf8)))
            let label = "\(UnicodeNameTests.hex(c.existing)) <- \(UnicodeNameTests.hex(c.offered))"
            do {
                #expect(try w.finish().savedItems.map(\.lastPathComponent) == [c.offered], "\(label)")
            } catch {
                w.abort()
                Issue.record("\(label): \(error)")
            }
            #expect(Self.names(in: dest).map(UnicodeNameTests.hex) == [UnicodeNameTests.hex(c.offered)], "\(label)")
            #expect((try? Data(contentsOf: dest.appendingPathComponent(c.offered + "/photo.jpg"))) == Data("jpeg".utf8),
                    "\(label)")
        }
        // Every one of the user's folders is in the volume's Trash, with the thesis still in it.
        // (".Trashes" itself cannot be listed on APFS: mode d-wx--x--t.)
        let trash = mount.appendingPathComponent(".Trashes/\(getuid())")
        let trashed = (FileManager.default.enumerator(atPath: trash.path)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix("/thesis.docx") && !$0.contains("/._") }
        #expect(trashed.count == Self.overwriteCases.count, "in the Trash: \(trashed)")
        for path in trashed {
            #expect((try? Data(contentsOf: trash.appendingPathComponent(path))) == Data("the user's thesis".utf8), "\(path)")
        }
        for c in Self.overwriteCases {
            #expect((try? Data(contentsOf: decoys.appendingPathComponent(c.existing + "/decoy.txt"))) == Data("decoy".utf8))
        }
        // Detached cleanly for fsck. Moving items to the Trash can leave the volume busy for a
        // moment ("hdiutil detach" exits with EBUSY), so that is waited out.
        for _ in 0..<20 {
            if try Self.run("/usr/bin/hdiutil", ["detach", mount.path]).0 == 0 { attached = false; break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        try #require(!attached, "the volume stayed busy")
        if fileSystem == "ExFAT" { #expect(try Self.exFATIsConsistent(image)) }
    }
}

/// What many small files and links really take on disk, against what the session sets aside for
/// an offer (`IncomingWriter.spaceBudget`). An offer may announce 0 bytes and send one-byte files
/// with long names, each of which takes blocks and metadata; set aside by bytes alone (what was
/// offered, plus 1 MiB), 62,560 of them once took 270 MiB past the reserve.
///
/// The allowance per item once assumed a "._" file fits in one block. It takes 4 KiB whatever
/// the cluster size, and FAT and exFAT keep a link as a 1,067-byte file, so with 512-byte
/// clusters a one-byte file took 5.7 KiB against 3 KiB set aside. And APFS, which keeps
/// attributes natively, was charged for a "._" file it never makes.
@Suite(.serialized) struct SpaceBudgetTests {
    /// File system, image size, newfs arguments, how many files and how many links.
    static let volumes: [(fs: String, size: String, fsargs: String?, files: Int, links: Int)] = [
        ("APFS", "64m", nil, 3000, 500),
        ("ExFAT", "300m", nil, 1000, 200),            // 32 KiB clusters
        ("MS-DOS FAT32", "64m", "-c 1", 1000, 300),   // 512-byte clusters
        ("ExFAT", "64m", "-b 512", 1000, 300),        // 512-byte clusters
    ]

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")),
          arguments: volumes.indices)
    func smallItemsStayWithinTheSpaceSetAside(volume: Int) throws {
        let v = Self.volumes[volume]
        let s = try Scratch()
        let image = s.url("volume.dmg").path, mount = s.url("mnt")
        try XSymRecordTests.hdiutil(["create", "-size", v.size, "-fs", v.fs, "-volname", "WCSPACE", "-o", image]
                                    + (v.fsargs.map { ["-fsargs", $0] } ?? []))
        try s.dir("mnt")
        try XSymRecordTests.hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path])
        defer { _ = try? XSymRecordTests.hdiutil(["detach", mount.path, "-force"]) }

        let before = try #require(FreeSpace.available(at: mount))
        let items = 2 + v.files + v.links
        let w = try IncomingWriter(destination: mount.appendingPathComponent("dl"), opKey: 1, topLevelNames: ["junk"],
                                   expectedCount: UInt64(items), offeredBytes: 0, decompress: false, overwrite: false)
        #expect(w.allocation == FreeSpace.allocation(at: mount))
        #expect(w.allocation.sidecars == (v.fs != "APFS"))
        if v.fsargs != nil { #expect(w.block == 512) }
        try w.receive(piece("junk", 2))
        try w.receive(piece("junk/sub", 2))
        for i in 0..<v.files {
            try w.receive(piece("junk/" + String(format: "%05d", i) + String(repeating: "f", count: 200), data: Data([0x41])))
        }
        // Links to the folder: what a link takes does not depend on its target.
        for i in 0..<v.links {
            try w.receive(piece("junk/" + String(format: "%05d", i) + String(repeating: "l", count: 200), 3, link: "sub"))
        }
        let out = try w.finish()
        #expect(out.warnings.isEmpty, "\(out.warnings)")
        sync()
        let after = try #require(FreeSpace.available(at: mount))
        let taken = before - min(before, after)
        let setAside = IncomingWriter.spaceBudget(bytes: 0, items: UInt64(items), allocation: w.allocation)
        #expect(taken > UInt64(v.files) * w.block, "the measurement sees each file's block")
        #expect(taken <= setAside, "\(v.fs) \(v.fsargs ?? ""): \(items) items took \(taken) bytes; \(setAside) were set aside")
    }
}
