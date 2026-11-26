// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
import WarpWire
@testable import WarpCore

/// A scratch directory per test.
struct Scratch {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("warpcore-tests-\(UUID().uuidString)", isDirectory: true)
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
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { $0.hasPrefix(".warpcore") }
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
}
