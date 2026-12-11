// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
import WarpWire
@testable import WarpCore

/// A cut transfer keeps the top-level items finished before the one in progress, as upstream
/// does (src/remote.py:483-488, src/transfers.py:195-216), and announces it in its TXT record.
@Suite struct KeepFinishedTests {
    func writer(_ s: Scratch, names: [String], count: UInt64 = 100, overwrite: Bool = false) throws -> IncomingWriter {
        try IncomingWriter(destination: s.url("dest"), opKey: 11, topLevelNames: names, expectedCount: count,
                           offeredBytes: 1 << 20, decompress: false, overwrite: overwrite)
    }

    func ls(_ s: Scratch, _ rel: String = "dest") throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: s.url(rel).path).sorted()
    }

    func stamped(_ p: WirePiece, _ seconds: UInt64) -> WirePiece {
        var p = p
        p.stamp.seconds = seconds
        return p
    }

    /// "a" (a file) and "b" (a folder) finished, "c" in progress: a and b land under their
    /// normal names (an existing "a" is kept, the new one is "a (1)"), c and the staging go.
    @Test func cutKeepsTheFinishedItems() throws {
        let s = try Scratch()
        try s.write("dest/a", Data("users own".utf8))
        let w = try writer(s, names: ["a", "b", "c", "d"])
        try w.receive(stamped(piece("a", data: Data("first".utf8), mode: 0o640), 1_600_000_000))
        try w.receive(stamped(piece("b", 2, mode: 0o750), 1_600_000_100))
        try w.receive(piece("b/one.txt", data: Data("one".utf8)))
        try w.receive(piece("b/sub", 2))
        try w.receive(piece("b/sub/two.txt", data: Data("two".utf8)))
        try w.receive(piece("c", 2))
        try w.receive(piece("c/half.txt", data: Data("HALF".utf8)))
        let staging = w.staging
        let kept = w.abort()
        #expect(kept.map(\.lastPathComponent) == ["a (1)", "b"])
        #expect(try ls(s) == ["a", "a (1)", "b"])
        #expect(try String(contentsOf: s.url("dest/a"), encoding: .utf8) == "users own")
        #expect(try String(contentsOf: s.url("dest/a (1)"), encoding: .utf8) == "first")
        #expect(try String(contentsOf: s.url("dest/b/sub/two.txt"), encoding: .utf8) == "two")
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        // Permissions and times as finish() sets them.
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: s.url("dest/a (1)").path)
        #expect((fileAttrs[.posixPermissions] as? Int) == 0o640)
        #expect((fileAttrs[.modificationDate] as? Date) == Date(timeIntervalSince1970: 1_600_000_000))
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: s.url("dest/b").path)
        #expect((dirAttrs[.posixPermissions] as? Int) == 0o750)
        #expect((dirAttrs[.modificationDate] as? Date) == Date(timeIntervalSince1970: 1_600_000_100))
    }

    /// The item the last piece belonged to goes even when all its bytes arrived.
    @Test func lastItemGoesEvenIfComplete() throws {
        let s = try Scratch()
        let w = try writer(s, names: ["a", "b"], count: 2)
        try w.receive(piece("a", data: Data("x".utf8)))
        try w.receive(piece("b", data: Data("y".utf8)))
        #expect(w.abort().map(\.lastPathComponent) == ["a"])
        #expect(try ls(s) == ["a"])
    }

    @Test func cutDuringTheFirstItemKeepsNothing() throws {
        let s = try Scratch()
        try s.write("dest/mine.txt", Data("mine".utf8))
        let w = try writer(s, names: ["a", "b"])
        try w.receive(piece("a", 2))
        try w.receive(piece("a/one.txt", data: Data("one".utf8)))
        try w.receive(piece("a/two.txt", data: Data("tw".utf8)))
        #expect(w.abort().isEmpty)
        #expect(try ls(s) == ["mine.txt"])
    }

    @Test func cutBeforeAnythingKeepsNothing() throws {
        let s = try Scratch()
        let w = try writer(s, names: ["a"])
        #expect(w.abort().isEmpty)
        #expect(try ls(s).isEmpty)
    }

    /// The checks finish() makes still hold for what a cut keeps: a link leaving its item is not
    /// made, a file holding a link record is dropped.
    @Test func hostileContentOfAFinishedItemIsStillRefused() throws {
        let s = try Scratch()
        let w = try writer(s, names: ["a", "b"])
        try w.receive(piece("a", 2))
        try w.receive(piece("a/f", data: Data("f".utf8)))
        try w.receive(piece("a/ok", 3, link: "f"))
        try w.receive(piece("a/out", 3, link: "../b"))
        try w.receive(piece("a/Photos.jpg", data: xsymRecord("/etc")))
        try w.receive(piece("b", data: Data("in progress".utf8)))
        #expect(w.abort().map(\.lastPathComponent) == ["a"])
        #expect(try ls(s) == ["a"])
        #expect(try ls(s, "dest/a") == ["f", "ok"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/a/ok").path) == "f")
    }

    /// A rejected frame cuts the transfer like any error: the items before it are kept.
    @Test func rejectionKeepsTheFinishedItems() throws {
        let s = try Scratch()
        let w = try writer(s, names: ["a", "b", "c"])
        try w.receive(piece("a", data: Data("x".utf8)))
        try w.receive(piece("b", data: Data("y".utf8)))
        #expect(throws: IncomingWriter.Rejection.notUnderOfferedItem("zzz")) { try w.receive(piece("zzz")) }
        // The last piece belonged to "b".
        #expect(w.abort().map(\.lastPathComponent) == ["a"])
        #expect(try ls(s) == ["a"])
    }

    /// A stop that ends finish() keeps what finished, the links already made and checked.
    @Test func stopDuringFinishKeepsTheFinishedItems() throws {
        let s = try Scratch()
        let w = try writer(s, names: ["a", "b"], count: 4)
        try w.receive(piece("a", 2))
        try w.receive(piece("a/f", data: Data("f".utf8)))
        try w.receive(piece("a/ok", 3, link: "f"))
        try w.receive(piece("b", data: Data("y".utf8)))
        #expect(throws: IncomingWriter.Rejection.stopped) { try w.finish(isStopped: { true }) }
        #expect(w.abort().map(\.lastPathComponent) == ["a"])
        #expect(try ls(s) == ["a"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.url("dest/a/ok").path) == "f")
    }

    func cutAfterB(_ s: Scratch) throws -> [IncomingWriter.KeptItem] {
        let w = try writer(s, names: ["a", "b", "c"])
        try w.receive(piece("a", data: Data("A".utf8)))
        try w.receive(piece("b", 2))
        try w.receive(piece("b/one.txt", data: Data("one".utf8)))
        try w.receive(piece("c", data: Data("C-half".utf8)))
        w.abort()
        return w.placed
    }

    func resend(_ s: Scratch, _ kept: [IncomingWriter.KeptItem]) throws {
        let w = try IncomingWriter(destination: s.url("dest"), opKey: 12, topLevelNames: ["a", "b", "c"],
                                   expectedCount: 4, offeredBytes: 1 << 20, decompress: false,
                                   overwrite: false, replaceable: kept)
        try w.receive(piece("a", data: Data("A".utf8)))
        try w.receive(piece("b", 2))
        try w.receive(piece("b/one.txt", data: Data("one".utf8)))
        try w.receive(piece("c", data: Data("C-whole".utf8)))
        _ = try w.finish()
    }

    /// A resend of a cut transfer (the whole share again, a retry) replaces the copies the cut
    /// kept instead of saving "a (1)" beside them, as upstream removes them before receiving.
    @Test func resendReplacesTheKeptCopies() throws {
        let s = try Scratch()
        let kept = try cutAfterB(s)
        #expect(kept.map(\.savedName) == ["a", "b"])
        #expect(try ls(s) == ["a", "b"])
        try resend(s, kept)
        #expect(try ls(s) == ["a", "b", "c"])
        #expect(try ls(s, "dest/b") == ["one.txt"])
        #expect(try String(contentsOf: s.url("dest/c"), encoding: .utf8) == "C-whole")
        #expect(kept.allSatisfy { !$0.isStillThere })
    }

    /// Kept under "a (1)" beside the user's own "a": the resend replaces "a (1)", never "a".
    @Test func resendReplacesOnlyTheKeptCopy() throws {
        let s = try Scratch()
        try s.write("dest/a", Data("users own".utf8))
        let kept = try cutAfterB(s)
        #expect(kept.map(\.savedName) == ["a (1)", "b"])
        try resend(s, kept)
        #expect(try ls(s) == ["a", "a (1)", "b", "c"])
        #expect(try String(contentsOf: s.url("dest/a"), encoding: .utf8) == "users own")
    }

    /// A kept copy changed since is the user's now: the resend is saved beside it.
    @Test func changedKeptCopyIsNotReplaced() throws {
        let s = try Scratch()
        let kept = try cutAfterB(s)
        try Data("edited".utf8).write(to: s.url("dest/a"))
        #expect(!kept[0].isStillThere && kept[1].isStillThere)
        try resend(s, kept)
        #expect(try ls(s) == ["a", "a (1)", "b", "c"])
        #expect(try String(contentsOf: s.url("dest/a"), encoding: .utf8) == "edited")
    }

    // MARK: The TXT key

    @Test func announcedAndRead() {
        let keys = DNSSDDiscovery.realTXT(hostname: "iOS-device", authPort: 42001, deviceKind: .iphone,
                                          alternate: true, keepsFinished: true)
        #expect(keys.map(\.0) == ["hostname", "type", "api-version", "auth-port", "device-type", "keeps-finished"])
        #expect(keys.last?.1 == "1")
        #expect(DNSSDDiscovery.Advertisement(ident: ConnectID(rawValue: "X"), hostname: "h", port: 1, authPort: 2,
                                             alternateKeyOrder: false).keepsFinishedItems)

        func read(_ entries: [(String, String)]) -> DiscoveredService {
            var s = DiscoveredService(ident: ConnectID(rawValue: "A-1"), hostname: nil, apiVersion: "1", authPort: 0,
                                      port: 0, isFlush: false, addresses: [])
            DNSSDDiscovery.read(DNSSDDiscovery.parseTXT(DNSSDDiscovery.encodeTXT(entries)), host: nil, port: 42000, into: &s)
            return s
        }
        let s = read(keys)
        #expect(s.keepsFinishedItems && s.deviceKind == .iphone && s.hostname == "iOS-device")
        let upstream = DNSSDDiscovery.realTXT(hostname: "thinkbook", authPort: 42001, deviceKind: nil, alternate: false)
        #expect(!read(upstream).keepsFinishedItems)
        #expect(!read(upstream + [("keeps-finished", "0")]).keepsFinishedItems)
        #expect(!read(upstream + [("keeps-finished", "yes")]).keepsFinishedItems)
    }
}
