// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
import WarpWire
@testable import WarpCore

extension WarpSession {
    /// Sends a note without `sendText`'s checks, the way the reference app can.
    func sendUncheckedNote(_ text: String, to peer: ConnectID) async throws {
        guard let link = peerTable[peer]?.link else { throw WarpError.peerNotOnline }
        var note = WireNote()
        note.ident = connectID.rawValue
        note.sentAt = nextOpKey()
        note.text = text
        _ = try await link.warp.sendTextMessage(note)
    }
}

/// Two complete sessions talking over loopback TLS, connected by address (no DNS-SD).
@Suite(.serialized) struct LoopbackTests {
    static func makeSession(_ name: String, code: String = "LoopbackGroup", autoAccept: Bool = false,
                            compression: Bool = true) throws -> (WarpSession, URL, UInt16) {
        let port = UInt16.random(in: 20000...40000) & ~1
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("warpcore-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let config = WarpConfiguration(groupCode: code, displayName: "Test \(name)", userName: name.lowercased(),
                                       hostname: name.lowercased(), port: port, authPort: port + 1,
                                       downloadDirectory: downloads, autoAccept: autoAccept,
                                       preferCompression: compression, useDiscovery: false,
                                       addressOverride: [IPAddress("127.0.0.1")!], bindAddress: "127.0.0.1")
        let session = WarpSession(configuration: config, store: EphemeralStateStore())
        // Drain events so the stream does not grow without bound.
        let verbose = ProcessInfo.processInfo.environment["WARP_TEST_LOG"] != nil
        Task {
            for await e in session.events where verbose {
                switch e {
                case .log(let l): print("[\(name)] \(l)")
                case .peer(let p): print("[\(name)] peer \(p.hostname) \(p.state)")
                case .transfer(let t): print("[\(name)] transfer \(t.title) \(t.state) \(t.bytesTransferred)")
                case .status(let s): print("[\(name)] status \(s)")
                default: break
                }
            }
        }
        return (session, downloads, port)
    }

    static func until(_ what: String, timeout: Double = 30, _ check: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("timed out waiting for \(what)")
        throw CancellationError()
    }

    static func state(_ s: WarpSession, of peer: ConnectID) async -> PeerState? {
        await s.peers().first { $0.id == peer }?.state
    }

    static func connectPair(_ a: WarpSession, _ b: WarpSession, bPort: UInt16) async throws {
        await a.start()
        await b.start()
        try await a.connect(toAddress: "127.0.0.1:\(bPort + 1)")
        try await until("both online") {
            let x = await state(a, of: b.connectID)
            let y = await state(b, of: a.connectID)
            return x == .online && y == .online
        }
    }

    @Test(arguments: [true, false])
    func folderTransferEndToEnd(compression: Bool) async throws {
        let (a, _, _) = try Self.makeSession("Alpha", compression: compression)
        let (b, bDownloads, bPort) = try Self.makeSession("Bravo", compression: compression)
        try await Self.connectPair(a, b, bPort: bPort)

        let src = try Scratch()
        let payload = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try src.write("album/one.bin", payload)
        try src.write("album/nested/two.txt", Data("two".utf8))
        try src.write("note.txt", Data("note".utf8))

        let id = try await a.send([src.url("album"), src.url("note.txt")], to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: id.key)  // the receiver names the other side
        try await Self.until("offer at B") {
            await b.transfers().first { $0.id == bid }?.state == .waitingForPermission
        }
        let offered = try #require(await b.transfers().first { $0.id == bid })
        #expect(offered.topLevelNames == ["album", "note.txt"])
        #expect(offered.itemCount == 5)  // album, album/nested, album/nested/two.txt, album/one.bin, note.txt

        await b.accept(bid)
        try await Self.until("finished on both sides") {
            let x = await a.transfers().first { $0.id == id }?.state
            let y = await b.transfers().first { $0.id == bid }?.state
            return x == .finished && y == .finished
        }
        #expect(try Data(contentsOf: bDownloads.appendingPathComponent("album/one.bin")) == payload)
        #expect(try String(contentsOf: bDownloads.appendingPathComponent("album/nested/two.txt"), encoding: .utf8) == "two")
        #expect(try String(contentsOf: bDownloads.appendingPathComponent("note.txt"), encoding: .utf8) == "note")
        let received = try #require(await b.transfers().first { $0.id == bid })
        #expect(received.bytesTransferred == UInt64(payload.count + 7))

        await a.stop()
        await b.stop()
    }

    @Test func declineAndText() async throws {
        let (a, _, _) = try Self.makeSession("Charlie")
        let (b, _, bPort) = try Self.makeSession("Delta")
        try await Self.connectPair(a, b, bPort: bPort)

        let src = try Scratch()
        try src.write("x.txt", Data("x".utf8))
        let id = try await a.send([src.url("x.txt")], to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: id.key)  // the receiver names the other side
        try await Self.until("offer") { await b.transfers().first { $0.id == bid }?.state == .waitingForPermission }
        await b.decline(bid)
        try await Self.until("declined at sender") {
            await a.transfers().first { $0.id == id }?.state == .cancelledByReceiver
        }

        try await a.sendText("hello there", to: b.connectID)
        try await Self.until("text") { await b.textNotes().contains { $0.text == "hello there" && $0.direction == .incoming } }

        // We refuse to send an empty note; the reference app does not, so a receiver must
        // accept one on the wire (OK reply) without surfacing it.
        await #expect(throws: WarpError.nothingToSend) { try await a.sendText(" \n", to: b.connectID) }
        try await a.sendUncheckedNote("", to: b.connectID)
        try await a.sendUncheckedNote("  \n\t", to: b.connectID)
        try await a.sendText("after", to: b.connectID)
        try await Self.until("text after empties") { await b.textNotes().contains { $0.text == "after" } }
        #expect(await b.textNotes().filter { $0.direction == .incoming }.map(\.text) == ["hello there", "after"])

        await a.stop()
        await b.stop()
    }

    @Test func senderCanStopMidway() async throws {
        let (a, _, _) = try Self.makeSession("Echo")
        let (b, bDownloads, bPort) = try Self.makeSession("Foxtrot", autoAccept: true)
        try await Self.connectPair(a, b, bPort: bPort)

        let src = try Scratch()
        // Big enough to still be streaming when we stop it.
        try src.write("big.bin", Data(count: 400 << 20))
        let id = try await a.send([src.url("big.bin")], to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: id.key)  // the receiver names the other side
        try await Self.until("transferring") { await a.transfers().first { $0.id == id }?.state == .transferring }
        await a.cancel(id)
        try await Self.until("stopped on receiver") {
            let s = await b.transfers().first { $0.id == bid }?.state
            return s == .stoppedBySender || s.map { if case .failed = $0 { true } else { false } } == true
        }
        // Nothing half-written left behind (cleanup finishes just after the state flips).
        try await Self.until("staging removed", timeout: 5) {
            ((try? FileManager.default.contentsOfDirectory(atPath: bDownloads.path)) ?? ["?"]).isEmpty
        }

        await a.stop()
        await b.stop()
    }

    @Test func wrongGroupCodeIsReported() async throws {
        let (a, _, _) = try Self.makeSession("Golf", code: "one-code")
        let (b, _, bPort) = try Self.makeSession("Hotel", code: "another-code")
        await a.start()
        await b.start()
        try await a.connect(toAddress: "127.0.0.1:\(bPort + 1)")
        try await Self.until("wrong code detected") {
            await Self.state(a, of: b.connectID) == .wrongGroupCode
        }
        await a.stop()
        await b.stop()
    }

    @Test func registrationCannotHijackOnlinePeer() async throws {
        let (a, _, _) = try Self.makeSession("India")
        let (b, _, bPort) = try Self.makeSession("Juliet")
        try await Self.connectPair(a, b, bPort: bPort)

        // Someone else claims to be A, at another address.
        var forged = WirePresence()
        forged.ident = a.connectID.rawValue
        forged.ip = "10.255.255.1"
        forged.port = 42000
        forged.authPort = 42001
        forged.apiVersion = 2
        let claim = forged
        let reply = try await RegistrationCall.with(IPAddress("127.0.0.1")!, port: bPort + 1) {
            try await $0.registerService(claim, options: .timeout(.seconds(5)))
        }
        #expect(reply.ident == b.connectID.rawValue)
        try await Task.sleep(for: .seconds(1))
        let seen = try #require(await b.peers().first { $0.id == a.connectID })
        #expect(seen.state == .online)
        #expect(seen.address == "127.0.0.1")

        await a.stop()
        await b.stop()
    }

    /// An app that has not started its session (still waiting for its group code) must not have
    /// it started by a background/foreground cycle; a running session must come back.
    @Test func resumeOnlyRestartsWhatSuspendStopped() async throws {
        let (never, _, _) = try Self.makeSession("Hotel")
        await never.suspend()
        await never.resume()
        #expect(await never.status == .stopped)

        let (running, _, _) = try Self.makeSession("India")
        await running.start()
        guard case .running = await running.status else { Issue.record("did not start"); return }
        await running.suspend()
        #expect(await running.status == .stopped)
        await running.resume()
        guard case .running = await running.status else { Issue.record("did not resume"); return }
        await running.stop()
    }

    @Test func manualAddressParsing() {
        #expect(WarpSession.parseManualAddress("192.168.1.92")?.1 == 42001)
        #expect(WarpSession.parseManualAddress("192.168.1.92:5000")?.1 == 5000)
        #expect(WarpSession.parseManualAddress("warpinator://10.0.0.5:42001?ipv6=fe80::1")?.0.description == "10.0.0.5")
        #expect(WarpSession.parseManualAddress("[fd00::5]:42001")?.0.description == "fd00::5")
        #expect(WarpSession.parseManualAddress("fd00::5")?.1 == 42001)
        #expect(WarpSession.parseManualAddress("host.local") == nil)
        #expect(WarpSession.parsePeerAddress("ipv4:192.168.1.92:51234")?.description == "192.168.1.92")
        #expect(WarpSession.parsePeerAddress("ipv6:[fd00::5]:51234")?.description == "fd00::5")
    }
}
