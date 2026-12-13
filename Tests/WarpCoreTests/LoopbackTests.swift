// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization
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

    /// An offer as given, the way a hostile peer can build one.
    func rawOffer(names: [String], key: UInt64, to peer: ConnectID, bytes: UInt64 = 10,
                  count: UInt64? = nil) -> WireOffer {
        var offer = WireOffer()
        offer.op = opRef(key)
        offer.senderDisplayName = configuration.displayName
        offer.receiverIdent = peer.rawValue
        offer.byteTotal = bytes
        offer.itemTotal = count ?? UInt64(names.count)
        offer.topLevelNames = names
        return offer
    }

    /// Sends an offer as given, the way a hostile peer can. Returns once the peer handled it.
    func sendRawOffer(names: [String], key: UInt64, to peer: ConnectID, bytes: UInt64 = 10,
                      count: UInt64? = nil) async throws {
        guard let link = peerTable[peer]?.link else { throw WarpError.peerNotOnline }
        let offer = rawOffer(names: names, key: key, to: peer, bytes: bytes, count: count)
        _ = try await link.warp.processTransferOpRequest(offer)
    }

    /// Handles `offers` as if they arrived back to back, then runs `then`, with no other work of
    /// this session in between: an accept they schedule runs only afterwards. That is the
    /// window a quick retry hits. Returns which offers were taken (the RPC succeeded).
    func receiveBackToBack(_ offers: [WireOffer], then: @Sendable () throws -> Void = {}) throws -> [Bool] {
        var taken: [Bool] = []
        for offer in offers {
            do { try offerReceived(offer); taken.append(true) } catch { taken.append(false) }
        }
        try then()
        return taken
    }

    /// Withdraws an offer sent with `sendRawOffer`.
    func withdrawRawOffer(key: UInt64, to peer: ConnectID) async throws {
        guard let link = peerTable[peer]?.link else { throw WarpError.peerNotOnline }
        _ = try await link.warp.cancelTransferOpRequest(opRef(key))
    }

    /// Pins what the download volume reports as free.
    func setFreeSpace(_ measure: @escaping @Sendable (URL) -> UInt64?) {
        freeSpace = measure
    }

    /// Runs `hold` in every receive job just before the writer's `finish()`.
    func setBeforeFinish(_ hold: @escaping @Sendable () async -> Void) {
        beforeFinish = hold
    }

    /// Sends StopTransfer for `key`, as the sending side does when its user stops a transfer.
    func sendRawHalt(key: UInt64, to peer: ConnectID) async throws {
        guard let link = peerTable[peer]?.link else { throw WarpError.peerNotOnline }
        var halt = WireHalt()
        halt.op = opRef(key)
        _ = try await link.warp.stopTransfer(halt)
    }

    /// Prepares an outgoing transfer of `urls` under `key` without offering it, so that a raw
    /// offer under that key is served when the peer accepts it.
    func stageOutgoing(_ urls: [URL], key: UInt64, to peer: ConnectID) throws {
        let plan = try OutgoingPlan.build(urls: urls)
        let id = TransferID(peer: peer, key: key)
        let t = TransferRecord(TransferSnapshot(id: id, direction: .outgoing, peerName: "", title: plan.title,
                                                state: .waitingForPermission))
        t.plan = plan
        transferTable[id] = t
    }

    /// Sends `offer` as built, the way a hostile peer can.
    func sendOffer(_ offer: WireOffer, to peer: ConnectID) async throws {
        guard let link = peerTable[peer]?.link else { throw WarpError.peerNotOnline }
        _ = try await link.warp.processTransferOpRequest(offer)
    }

    /// Adds a record for `id` holding `link`, in `state`, as a connection attempt that got that
    /// far leaves it. Returns the attempt's generation.
    func addPeerForTest(_ id: ConnectID, link: PeerLink, state: PeerState) -> Int {
        let r = PeerRecord(id: id, hostname: "half-open", address: IPAddress("127.0.0.1"), port: 9, authPort: 9,
                           apiVersion: "2", manual: true)
        r.link = link
        r.snapshot.state = state
        peerTable[id] = r
        return r.generation
    }

    func connectTaskForTest(_ id: ConnectID) -> Task<Void, Never>? { peerTable[id]?.connectTask }

    /// Puts `id`'s record back in `state`, keeping its channel, as a connection attempt that
    /// has not yet seen the peer connect back leaves it.
    func forcePeerStateForTest(_ id: ConnectID, _ state: PeerState) {
        peerTable[id]?.snapshot.state = state
    }

    /// What the record for `id` keeps of its offer.
    func keptOfferForTest(_ id: TransferID) -> WireOffer? { transferTable[id]?.offer }

    var certificateForTest: String? { identity?.certificatePEM }

    func setRefreshIntervalForTest(_ interval: Duration) { refreshInterval = interval }

    /// The channel `id`'s record holds.
    func linkForTest(_ id: ConnectID) -> PeerLink? { peerTable[id]?.link }
}

/// A session's events in the order it emitted them (`makeSession(onEvent:)`).
final class EventLog: Sendable {
    private let events = Mutex<[WarpEvent]>([])

    func record(_ event: WarpEvent) { events.withLock { $0.append(event) } }

    var count: Int { events.withLock { $0.count } }

    /// The events from the `start`th on.
    func since(_ start: Int) -> [WarpEvent] { events.withLock { Array($0.dropFirst(start)) } }
}

/// A one-shot gate to hold a receive job at (`WarpSession.beforeFinish`). Waiting ignores
/// cancellation, as the writer's last steps do.
final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var reached = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    /// How many times `wait()` was called.
    var reached: Int { state.withLock { $0.reached } }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go = state.withLock { s in
                s.reached += 1
                if !s.isOpen { s.waiting.append(c) }
                return s.isOpen
            }
            if go { c.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { s in
            s.isOpen = true
            defer { s.waiting = [] }
            return s.waiting
        }
        for c in waiting { c.resume() }
    }
}

/// Two complete sessions talking over loopback TLS, connected by address (no DNS-SD).
@Suite(.serialized) struct LoopbackTests {
    /// Port pairs for test sessions: one sequence per test process from a random even base, so no
    /// two sessions of a run share a pair. Random picks did, about once in 10,000 pairs (seen
    /// 2026-12-02): B could not bind, and A's registration reached A's own server.
    private static let nextPort = Mutex(UInt16.random(in: 20000...30000) & ~1)

    static func takePortPair() -> UInt16 {
        nextPort.withLock { next in
            defer { next = next >= 40000 ? 20000 : next + 2 }
            return next
        }
    }

    static func makeSession(_ name: String, code: String = "LoopbackGroup", autoAccept: Bool = false,
                            overwrite: Bool = false, compression: Bool = true,
                            minimumFreeSpace: UInt64 = 64 << 20,
                            onEvent: (@Sendable (WarpEvent) -> Void)? = nil) throws -> (WarpSession, URL, UInt16) {
        let port = takePortPair()
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("warptransfer-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let config = WarpConfiguration(groupCode: code, displayName: "Test \(name)", userName: name.lowercased(),
                                       hostname: name.lowercased(), port: port, authPort: port + 1,
                                       downloadDirectory: downloads, autoAccept: autoAccept,
                                       overwriteExisting: overwrite, preferCompression: compression,
                                       useDiscovery: false, addressOverride: [IPAddress("127.0.0.1")!],
                                       bindAddress: "127.0.0.1", minimumFreeSpace: minimumFreeSpace)
        let session = WarpSession(configuration: config, store: EphemeralStateStore())
        // Drain events so the stream does not grow without bound. `onEvent` sees each one first:
        // the stream has room for one consumer only.
        let verbose = ProcessInfo.processInfo.environment["WARP_TEST_LOG"] != nil
        Task {
            for await e in session.events {
                onEvent?(e)
                guard verbose else { continue }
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
        // Counted in rounds, not by the clock: in a full run, tests that block the shared pool
        // (hdiutil) can stall this loop, and what it waits for, for half a minute at a time.
        for _ in 0..<Int(timeout * 10) {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        if await check() { return }
        Issue.record("timed out waiting for \(what)")
        throw CancellationError()
    }

    static func state(_ s: WarpSession, of peer: ConnectID) async -> PeerState? {
        await s.peers().first { $0.id == peer }?.state
    }

    /// Registers `ident` with the session listening on `port` (plaintext, as anyone can), with
    /// ports nothing listens on, so its dial-back fails; then opens TLS to it that checks
    /// nothing: all a host without the group code can do.
    static func preAuthClient(registering ident: String, at port: UInt16) async throws
        -> (ClientHandle<PosixClient>, WireWarp.Client<PosixClient>) {
        var presence = WirePresence()
        presence.ident = ident
        presence.hostname = "evil"
        presence.port = 9
        presence.authPort = 9
        presence.apiVersion = 2
        let claim = presence
        _ = try await RegistrationCall.with(IPAddress("127.0.0.1")!, port: port + 1) {
            try await $0.registerService(claim, options: .timeout(.seconds(5)))
        }
        let transport = try PosixClient(target: resolvableTarget(IPAddress("127.0.0.1")!, port: port),
                                        transportSecurity: .tls { $0.serverCertificateVerification = .noVerification })
        let handle = ClientHandle(transport: transport)
        return (handle, WireWarp.Client(wrapping: handle.client))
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

    /// A sender may repeat an offer under the same key (its retry). The repeat is what will be
    /// written, so it must pass the same checks and be what the user is shown, and it must name
    /// the same items. Before, a retry skipped the checks, revived a refused offer, and could
    /// swap in other names under the user's (or an auto-accept's) answer.
    @Test func retriedOfferIsCheckedAndShown() async throws {
        let (a, _, _) = try Self.makeSession("Kilo")
        let (b, bDownloads, bPort) = try Self.makeSession("Lima")
        try await Self.connectPair(a, b, bPort: bPort)
        let unsafe = TransferState.failed("The offer contains unsafe file names")

        // A refused offer stays refused when repeated, and accepting it does nothing.
        let key = await a.nextOpKey()
        let bid = TransferID(peer: a.connectID, key: key)
        func shown() async -> TransferSnapshot? { await b.transfers().first { $0.id == bid } }
        let evil = "../\u{301}x"
        try await a.sendRawOffer(names: [evil], key: key, to: b.connectID)
        #expect(await shown()?.state == unsafe)
        try await a.sendRawOffer(names: [evil], key: key, to: b.connectID)
        #expect(await shown()?.state == unsafe)
        await b.accept(bid)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await shown()?.state == unsafe)

        // A retry is checked like a first offer.
        let key2 = await a.nextOpKey()
        let bid2 = TransferID(peer: a.connectID, key: key2)
        func shown2() async -> TransferSnapshot? { await b.transfers().first { $0.id == bid2 } }
        try await a.sendRawOffer(names: ["holiday.jpg"], key: key2, to: b.connectID)
        #expect(await shown2()?.state == .waitingForPermission)
        try await a.sendRawOffer(names: ["holiday.jpg"], key: key2, to: b.connectID, count: 0)
        #expect(await shown2()?.state == unsafe)

        // And a retry that names other items is refused, without changing what is shown.
        let key3 = await a.nextOpKey()
        let bid3 = TransferID(peer: a.connectID, key: key3)
        func shown3() async -> TransferSnapshot? { await b.transfers().first { $0.id == bid3 } }
        try await a.sendRawOffer(names: ["holiday.jpg"], key: key3, to: b.connectID)
        await #expect(throws: (any Error).self) {
            try await a.sendRawOffer(names: ["other.jpg"], key: key3, to: b.connectID)
        }
        #expect(await shown3()?.topLevelNames == ["holiday.jpg"])
        #expect(await shown3()?.state == .failed("The device changed what it offered"))
        await b.accept(bid3)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await shown3()?.state == .failed("The device changed what it offered"))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: bDownloads.path)) == [])

        await a.stop()
        await b.stop()
    }

    /// The red team's race. With auto-accept and overwrite on, an offer of a new name schedules
    /// an accept; a retry under the same key lands before it runs and names the user's file.
    /// The scheduled accept then took the retry, and the user's file went to the Trash (on iOS,
    /// deleted) without the overwrite question ever being asked.
    @Test func retryCannotSwapInOtherItemsBeforeAnAutoAccept() async throws {
        let (a, _, _) = try Self.makeSession("Mike")
        let (b, bDownloads, bPort) = try Self.makeSession("November", autoAccept: true, overwrite: true)
        try await Self.connectPair(a, b, bPort: bPort)
        let mine = bDownloads.appendingPathComponent("keep.txt")
        try Data("mine".utf8).write(to: mine)
        let src = try Scratch()
        try src.write("keep.txt", Data("theirs".utf8))
        let key = await a.nextOpKey()
        try await a.stageOutgoing([src.url("keep.txt")], key: key, to: b.connectID)

        let first = await a.rawOffer(names: ["fresh.txt"], key: key, to: b.connectID)
        let retry = await a.rawOffer(names: ["keep.txt"], key: key, to: b.connectID)
        #expect(try await b.receiveBackToBack([first, retry]) == [true, false])
        try await Task.sleep(for: .milliseconds(1500))   // what a wrongly started transfer needs to finish

        #expect(try String(contentsOf: mine, encoding: .utf8) == "mine")
        #expect(try FileManager.default.contentsOfDirectory(atPath: bDownloads.path) == ["keep.txt"])
        let shown = await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) }
        #expect(shown?.topLevelNames == ["fresh.txt"])
        #expect(shown?.state == .failed("The device changed what it offered"))

        await a.stop()
        await b.stop()
    }

    /// The same race with the same names: the retry now announces more than the disk holds, so
    /// it must wait for the user. The accept scheduled for the first offer must not take it.
    @Test func autoAcceptAppliesOnlyToTheOfferItJudged() async throws {
        let (a, _, _) = try Self.makeSession("Oscar")
        let (b, bDownloads, bPort) = try Self.makeSession("Papa", autoAccept: true)
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("late.bin", Data("data".utf8))
        let key = await a.nextOpKey()
        try await a.stageOutgoing([src.url("late.bin")], key: key, to: b.connectID)

        let first = await a.rawOffer(names: ["late.bin"], key: key, to: b.connectID)
        let retry = await a.rawOffer(names: ["late.bin"], key: key, to: b.connectID, bytes: 1 << 49)
        #expect(try await b.receiveBackToBack([first, retry]) == [true, true])
        try await Task.sleep(for: .milliseconds(1500))

        let shown = await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) }
        #expect(shown?.insufficientSpace == true)
        #expect(shown?.state == .waitingForPermission)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bDownloads.path) == [])

        await a.stop()
        await b.stop()
    }

    /// Per-device auto-accept: with the global flag off, an offer from a listed device is taken
    /// without asking and one from any other device waits. A new list applies at once, without a
    /// restart, to the offers that arrive from then on; one already waiting keeps waiting.
    @Test func autoAcceptPerDevice() async throws {
        let (a, _, _) = try Self.makeSession("Quebec7")
        let (c, _, _) = try Self.makeSession("Romeo7")
        let (b, bDownloads, bPort) = try Self.makeSession("Sierra7")
        await b.setAutoAcceptPeers([a.connectID])
        try await Self.connectPair(a, b, bPort: bPort)
        try await Self.connectPair(c, b, bPort: bPort)
        let src = try Scratch()
        for name in ["a1.txt", "a2.txt", "c1.txt", "c2.txt"] { try src.write(name, Data(name.utf8)) }
        func state(_ id: TransferID) async -> TransferState? { await b.transfers().first { $0.id == id }?.state }
        func send(_ name: String, from s: WarpSession) async throws -> TransferID {
            let id = try await s.send([src.url(name)], to: b.connectID)
            return TransferID(peer: s.connectID, key: id.key)
        }

        let a1 = try await send("a1.txt", from: a)
        try await Self.until("a1 taken") { await state(a1) == .finished }
        let c1 = try await send("c1.txt", from: c)
        try await Self.until("c1 offered") { await state(c1) == .waitingForPermission }

        await b.setAutoAcceptPeers([c.connectID])
        let c2 = try await send("c2.txt", from: c)
        try await Self.until("c2 taken") { await state(c2) == .finished }
        let a2 = try await send("a2.txt", from: a)
        try await Self.until("a2 offered") { await state(a2) == .waitingForPermission }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await state(a2) == .waitingForPermission)
        #expect(await state(c1) == .waitingForPermission)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bDownloads.path).sorted() == ["a1.txt", "c2.txt"])
        #expect(await b.currentConfiguration().autoAccept == false)

        await a.stop()
        await c.stop()
        await b.stop()
    }

    /// Auto-accept with overwrite on runs only when no offered name is taken, so it never agreed
    /// to replace anything. A file that takes the name before the accept runs is the user's.
    @Test func autoAcceptNeverReplacesAFile() async throws {
        let (a, _, _) = try Self.makeSession("Quebec")
        let (b, bDownloads, bPort) = try Self.makeSession("Romeo", autoAccept: true, overwrite: true)
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("late.txt", Data("theirs".utf8))
        let key = await a.nextOpKey()
        try await a.stageOutgoing([src.url("late.txt")], key: key, to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: key)

        let mine = bDownloads.appendingPathComponent("late.txt")
        let offer = await a.rawOffer(names: ["late.txt"], key: key, to: b.connectID)
        #expect(try await b.receiveBackToBack([offer], then: { try Data("mine".utf8).write(to: mine) }) == [true])
        try await Self.until("received") { await b.transfers().first { $0.id == bid }?.state == .finished }

        #expect(try String(contentsOf: mine, encoding: .utf8) == "mine")
        #expect(try String(contentsOf: bDownloads.appendingPathComponent("late (1).txt"), encoding: .utf8) == "theirs")

        await a.stop()
        await b.stop()
    }

    /// A symlink under an offered name, dangling or looping, is replaced on overwrite just like
    /// a file, so it must raise the question (and hold back auto-accept). `fileExists` follows
    /// the link and said nothing was there.
    @Test(arguments: ["gone", "report.pdf"])
    func linkUnderAnOfferedNameRaisesTheOverwriteQuestion(linkTarget: String) async throws {
        let (a, _, _) = try Self.makeSession("Sierra")
        let (b, bDownloads, bPort) = try Self.makeSession("Tango", autoAccept: true, overwrite: true)
        try await Self.connectPair(a, b, bPort: bPort)
        let link = bDownloads.appendingPathComponent("report.pdf").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: linkTarget)
        let key = await a.nextOpKey()

        try await a.sendRawOffer(names: ["report.pdf"], key: key, to: b.connectID)
        let shown = await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) }
        #expect(shown?.wouldOverwrite == true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) }?.state
                == .waitingForPermission)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == linkTarget)

        await a.stop()
        await b.stop()
    }

    /// The announced total is the peer's to choose and the reserve the user's; their sum used
    /// to wrap and pass the free-space check.
    @Test func freeSpaceCheckDoesNotWrap() async throws {
        let (a, _, _) = try Self.makeSession("Uniform")
        let (b, _, bPort) = try Self.makeSession("Victor", autoAccept: true, minimumFreeSpace: .max - 100)
        try await Self.connectPair(a, b, bPort: bPort)
        let key = await a.nextOpKey()
        try await a.sendRawOffer(names: ["big.bin"], key: key, to: b.connectID, bytes: 1000)
        let shown = await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) }
        #expect(shown?.insufficientSpace == true)
        #expect(shown?.state == .waitingForPermission)

        await a.stop()
        await b.stop()
    }

    /// The download folder does not exist yet: the CLI's default before its first transfer, or
    /// a folder the user deleted. Its free space could not be read, the check was skipped, and
    /// auto-accept took a 512 TiB offer.
    @Test func freeSpaceIsCheckedForAFolderNotYetMade() async throws {
        let (a, _, _) = try Self.makeSession("Whiskey")
        let (b, bDownloads, bPort) = try Self.makeSession("Xray", autoAccept: true)
        try FileManager.default.removeItem(at: bDownloads)
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("x.bin", Data("tiny".utf8))
        let key = await a.nextOpKey()
        try await a.stageOutgoing([src.url("x.bin")], key: key, to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: key)

        try await a.sendRawOffer(names: ["x.bin"], key: key, to: b.connectID, bytes: 1 << 49)
        #expect(await b.transfers().first { $0.id == bid }?.insufficientSpace == true)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await b.transfers().first { $0.id == bid }?.state == .waitingForPermission)
        #expect(!FileManager.default.fileExists(atPath: bDownloads.path))

        await a.stop()
        await b.stop()
    }

    /// Free space that cannot be measured at all counts as too little: the user is asked.
    @Test func unmeasurableSpaceHoldsAutoAccept() async throws {
        let (a, _, _) = try Self.makeSession("Yankee")
        let (b, bDownloads, bPort) = try Self.makeSession("Zulu", autoAccept: true)
        await b.setFreeSpace { _ in nil }
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("x.bin", Data("tiny".utf8))
        let key = await a.nextOpKey()
        try await a.stageOutgoing([src.url("x.bin")], key: key, to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: key)

        try await a.sendRawOffer(names: ["x.bin"], key: key, to: b.connectID)
        #expect(await b.transfers().first { $0.id == bid }?.insufficientSpace == true)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await b.transfers().first { $0.id == bid }?.state == .waitingForPermission)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bDownloads.path) == [])

        await a.stop()
        await b.stop()
    }

    /// Each offer was judged alone against the free space, as if no other transfer were
    /// running: two that fit one at a time were both accepted, together eating into the
    /// reserve. An automatic accept now judges again when it runs, counting what transfers
    /// already under way may still write. The volume is pinned at 100 MiB above the reserve.
    @Test func offersAcceptedTogetherShareTheSpace() async throws {
        let (a, _, _) = try Self.makeSession("Alpha2")
        let (b, bDownloads, bPort) = try Self.makeSession("Bravo2", autoAccept: true, minimumFreeSpace: 1 << 30)
        await b.setFreeSpace { _ in (1 << 30) + (100 << 20) }
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("p1.bin", Data("one".utf8))
        try src.write("p2.bin", Data("two".utf8))
        let k1 = await a.nextOpKey(), k2 = await a.nextOpKey()
        try await a.stageOutgoing([src.url("p1.bin")], key: k1, to: b.connectID)
        try await a.stageOutgoing([src.url("p2.bin")], key: k2, to: b.connectID)
        let o1 = await a.rawOffer(names: ["p1.bin"], key: k1, to: b.connectID, bytes: 60 << 20)
        let o2 = await a.rawOffer(names: ["p2.bin"], key: k2, to: b.connectID, bytes: 60 << 20)
        let ids = [TransferID(peer: a.connectID, key: k1), TransferID(peer: a.connectID, key: k2)]

        // Both are judged before either accept runs: each fits on its own.
        #expect(try await b.receiveBackToBack([o1, o2]) == [true, true])
        try await Self.until("one received") {
            await b.transfers().contains { ids.contains($0.id) && $0.state == .finished }
        }
        try await Task.sleep(for: .milliseconds(1000))
        let shown = await b.transfers().filter { ids.contains($0.id) }
        #expect(shown.filter { $0.state == .finished }.count == 1)
        let held = try #require(shown.first { $0.state != .finished })
        #expect(held.state == .waitingForPermission)
        #expect(held.insufficientSpace)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bDownloads.path).count == 1)

        await a.stop()
        await b.stop()
    }

    /// RegisterService is plaintext and makes a peer record for any ident, and the TLS port asks
    /// for no client certificate. So a host without the group code could register an ident,
    /// then leave offers under it, each one kept with all its names, under a sender name of its
    /// choosing. Offers now need a peer whose certificate opened and that we have a channel to.
    @Test func offersNeedAConnectedPeer() async throws {
        let (b, _, bPort) = try Self.makeSession("Charlie2")
        await b.start()
        let ident = "EVIL-HOST-00000000000000000001"
        let (handle, warp) = try await Self.preAuthClient(registering: ident, at: bPort)
        defer { handle.close() }
        #expect(await b.peers().contains { $0.id.rawValue == ident })
        for i in 0..<3 {
            var offer = WireOffer()
            offer.op.ident = ident
            offer.op.opKey = UInt64(1000 + i)
            offer.senderDisplayName = "Alice's MacBook (trusted)"
            offer.byteTotal = 1
            offer.itemTotal = 1
            offer.topLevelNames = ["file\(i).txt"]
            let sent = offer
            await #expect(throws: (any Error).self) {
                _ = try await warp.processTransferOpRequest(sent, options: .timeout(.seconds(10)))
            }
        }
        #expect(await b.transfers().isEmpty)

        await b.stop()
    }

    /// The pending-offer cap counted only offers still waiting. Refused and withdrawn ones
    /// stayed, with every name, for as long as the session ran. Now every incoming record of
    /// a peer counts, and the oldest that are over make room for new offers.
    @Test func refusedAndWithdrawnOffersDoNotPileUp() async throws {
        let (a, _, _) = try Self.makeSession("Delta2")
        let (b, _, bPort) = try Self.makeSession("Echo2")
        try await Self.connectPair(a, b, bPort: bPort)
        func held() async -> [TransferSnapshot] { await b.transfers().filter { $0.id.peer == a.connectID } }

        for _ in 0..<100 {   // refused: one unsafe name
            try await a.sendRawOffer(names: ["fine.txt", ".."], key: await a.nextOpKey(), to: b.connectID)
        }
        for i in 0..<100 {   // withdrawn right away
            let key = await a.nextOpKey()
            try await a.sendRawOffer(names: ["file\(i).txt"], key: key, to: b.connectID)
            try await a.withdrawRawOffer(key: key, to: b.connectID)
        }
        #expect(await held().count == WarpSession.maxOffersPerPeer)
        #expect(await held().allSatisfy { !$0.state.isActive })

        // Offers still waiting are never dropped to make room: past the cap, new ones are refused.
        for i in 0..<WarpSession.maxOffersPerPeer {
            try await a.sendRawOffer(names: ["wait\(i).txt"], key: await a.nextOpKey(), to: b.connectID)
        }
        await #expect(throws: (any Error).self) {
            try await a.sendRawOffer(names: ["one-too-many.txt"], key: await a.nextOpKey(), to: b.connectID)
        }
        #expect(await held().count == WarpSession.maxOffersPerPeer)
        #expect(await held().allSatisfy { $0.state == .waitingForPermission })

        await a.stop()
        await b.stop()
    }

    /// DNS-SD is unauthenticated: anyone can answer for a peer's instance name. One record
    /// naming an online peer's ident, at another port, tore down the live, certificate-pinned
    /// connection and redialled where the record said (registration was already held to this).
    @Test func discoveryRecordCannotHijackAnOnlinePeer() async throws {
        let (a, _, _) = try Self.makeSession("Foxtrot2")
        let (b, _, bPort) = try Self.makeSession("Golf2")
        try await Self.connectPair(a, b, bPort: bPort)
        let spoof = DiscoveredService(ident: a.connectID, hostname: "spoofed", apiVersion: "2", authPort: 9,
                                      port: 9, isFlush: false, addresses: [IPAddress("127.0.0.1")!])
        await b.discovered(spoof)
        try await Task.sleep(for: .seconds(2))
        let seen = try #require(await b.peers().first { $0.id == a.connectID })
        #expect(seen.state == .online)
        #expect(seen.hostname == "foxtrot2")
        try await b.sendText("still connected", to: a.connectID)

        // Kept for the next dial, which comes only once this connection is gone (here, asked
        // for): a peer that really moved is still followed.
        await b.reconnect(a.connectID)
        try await Self.until("next dial uses the record", timeout: 10) {
            await b.peers().first { $0.id == a.connectID }?.hostname == "spoofed"
        }

        await a.stop()
        await b.stop()
    }

    /// A discovered peer's stated type and SRV target reach its snapshot from the first record
    /// on, and the title moves to its own name once it is online. A record seen while it is
    /// online changes nothing until the next dial, the type included.
    @Test func discoveredTypeAndHostReachTheSnapshot() async throws {
        let (a, _, aPort) = try Self.makeSession("Kilo4")
        let (b, _, _) = try Self.makeSession("Lima4")
        await a.start()
        await b.start()
        let record = DiscoveredService(ident: a.connectID, hostname: "alices-macbook", apiVersion: "2",
                                       authPort: aPort + 1, port: aPort, isFlush: false,
                                       addresses: [IPAddress("127.0.0.1")!], deviceKind: .macbook,
                                       target: "Alices-MacBook.local.")
        await b.discovered(record)
        let first = try #require(await b.peers().first { $0.id == a.connectID })
        #expect(first.deviceType == DeviceType(kind: .macbook, basis: .stated))
        #expect(first.srvTarget == "Alices-MacBook.local.")
        #expect(first.title == "alices-macbook")
        #expect(first.machineLine == "MacBook")

        try await Self.until("online") { await Self.state(b, of: a.connectID) == .online }
        let seen = try #require(await b.peers().first { $0.id == a.connectID })
        #expect(seen.deviceType == DeviceType(kind: .macbook, basis: .stated))
        #expect(seen.shownHost == "alices-macbook")
        #expect(seen.title == "Test Kilo4")
        #expect(seen.machineLine == "alices-macbook · MacBook")
        #expect(seen.symbolName == "macbook")

        var spoof = record
        spoof.deviceKind = .windows
        spoof.target = "elsewhere.local."
        await b.discovered(spoof)
        let after = try #require(await b.peers().first { $0.id == a.connectID })
        #expect(after.state == .online)
        #expect(after.deviceType == DeviceType(kind: .macbook, basis: .stated))
        #expect(after.srvTarget == "Alices-MacBook.local.")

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

    /// Text notes were held to less than offers (`offersNeedAConnectedPeer`): a known ident was
    /// enough, so a host without the group code registered one and left 200 notes of 1 MiB.
    @Test func notesNeedAConnectedPeer() async throws {
        let (b, _, bPort) = try Self.makeSession("Lima2")
        await b.start()
        let ident = "EVIL-HOST-00000000000000000002"
        let (handle, warp) = try await Self.preAuthClient(registering: ident, at: bPort)
        defer { handle.close() }
        #expect(await b.peers().contains { $0.id.rawValue == ident })
        for i in 0..<3 {
            var note = WireNote()
            note.ident = ident
            note.sentAt = UInt64(i)
            note.text = String(repeating: "spam ", count: 1000)
            let sent = note
            await #expect(throws: (any Error).self) {
                _ = try await warp.sendTextMessage(sent, options: .timeout(.seconds(10)))
            }
        }
        #expect(await b.textNotes().isEmpty)

        await b.stop()
    }

    /// A connected peer's ident is public (its DNS-SD name) and the TLS port authenticates no
    /// caller, so anyone can still send notes under it, and every note was kept. Now the
    /// oldest are forgotten past `maxNoteBytesKept` bytes or `maxNotesKept` notes.
    @Test func notesKeptAreBounded() async throws {
        let (a, _, _) = try Self.makeSession("Mike2")
        let (b, _, bPort) = try Self.makeSession("November2")
        try await Self.connectPair(a, b, bPort: bPort)
        for i in 0..<WarpSession.maxNotesKept + 5 { try await a.sendUncheckedNote("note \(i)", to: b.connectID) }
        var kept = await b.textNotes()
        #expect(kept.count == WarpSession.maxNotesKept)
        #expect(kept.first?.text == "note 5")
        #expect(kept.last?.text == "note \(WarpSession.maxNotesKept + 4)")

        // By bytes too (kept directly: a megabyte over loopback takes a while in a debug build).
        let mib = String(repeating: "n", count: 1 << 20)
        let sent = WarpSession.maxNoteBytesKept >> 20 + 8
        for i in 0..<sent { await b.keepNote(TextNote(peer: a.connectID, direction: .incoming, text: "\(i) " + mib)) }
        kept = await b.textNotes()
        #expect(kept.reduce(0) { $0 + $1.text.utf8.count } <= WarpSession.maxNoteBytesKept)
        #expect(kept.count >= (WarpSession.maxNoteBytesKept >> 20) - 1)
        #expect(kept.last?.text.hasPrefix("\(sent - 1) ") == true)

        await a.stop()
        await b.stop()
    }

    /// DNS-SD is unauthenticated, so a host without the group code announced new instance names
    /// whose records led to a real member. Each fetched the member's certificate, which opened,
    /// the member answered the duplex check, and each name came online with its own allowance of
    /// offers (`maxOffersPerPeer`), which the host filled over TLS that checks nothing. A
    /// certificate another record is connected with now keeps such a name offline.
    @Test func namesAliasingAConnectedPeerStayOffline() async throws {
        let (a, _, aPort) = try Self.makeSession("Oscar2")
        let (b, _, bPort) = try Self.makeSession("Papa2")
        try await Self.connectPair(a, b, bPort: bPort)
        let aliases = (0..<3).map { ConnectID(rawValue: "ALIAS-\($0)-0000000000000000000\($0)") }
        for alias in aliases {
            await b.discovered(DiscoveredService(ident: alias, hostname: "alias", apiVersion: "2", authPort: aPort + 1,
                                                 port: aPort, isFlush: false, addresses: [IPAddress("127.0.0.1")!]))
        }
        try await Self.until("every alias refused", timeout: 20) {
            for alias in aliases {
                guard case .unreachable(let why)? = await Self.state(b, of: alias),
                      why.contains(a.connectID.rawValue) else { return false }
            }
            return true
        }

        let transport = try PosixClient(target: resolvableTarget(IPAddress("127.0.0.1")!, port: bPort),
                                        transportSecurity: .tls { $0.serverCertificateVerification = .noVerification })
        let handle = ClientHandle(transport: transport)
        defer { handle.close() }
        let warp = WireWarp.Client(wrapping: handle.client)
        for (i, alias) in aliases.enumerated() {
            var offer = WireOffer()
            offer.op.ident = alias.rawValue
            offer.op.opKey = UInt64(5000 + i)
            offer.senderDisplayName = "Alice's MacBook (trusted)"
            offer.byteTotal = 1
            offer.itemTotal = 1
            offer.topLevelNames = ["file\(i).txt"]
            let sent = offer
            await #expect(throws: (any Error).self) {
                _ = try await warp.processTransferOpRequest(sent, options: .timeout(.seconds(10)))
            }
        }
        #expect(await b.transfers().isEmpty)
        // The member itself is untouched.
        #expect(await Self.state(b, of: a.connectID) == .online)
        try await b.sendText("still here", to: a.connectID)

        await a.stop()
        await b.stop()
    }

    /// A stop cannot interrupt the writer's last steps (`IncomingWriter.finish`), and a peer can
    /// make them long (150,000 links took seconds). A retry under the same key in that window
    /// was taken: a second job started beside the first, the first one's end then marked the
    /// record over while the second still wrote, and neither the free-space check, the user's
    /// stop and clear, the transfer list nor `hasActiveTransfers()` saw the second; the stopped
    /// job's items were saved too. Here the first job is held where finish() starts. The volume
    /// is pinned at 100 MiB above the reserve.
    @Test func aStoppedJobKeepsItsRecordUntilItEnds() async throws {
        let reserve: UInt64 = 1 << 30
        let (a, _, _) = try Self.makeSession("Quebec2")
        let (b, bDownloads, bPort) = try Self.makeSession("Romeo2", autoAccept: true, minimumFreeSpace: reserve)
        await b.setFreeSpace { _ in reserve + (100 << 20) }
        let gate = Gate()
        defer { gate.open() }
        await b.setBeforeFinish { await gate.wait() }
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("p.bin", Data("payload".utf8))
        let k = await a.nextOpKey(), k2 = await a.nextOpKey()
        let id = TransferID(peer: a.connectID, key: k), id2 = TransferID(peer: a.connectID, key: k2)
        func shown(_ id: TransferID) async -> TransferSnapshot? { await b.transfers().first { $0.id == id } }

        try await a.stageOutgoing([src.url("p.bin")], key: k, to: b.connectID)
        try await a.sendRawOffer(names: ["p.bin"], key: k, to: b.connectID, bytes: 60 << 20)
        try await Self.until("the job is about to finish") { gate.reached == 1 }
        try await a.sendRawHalt(key: k, to: b.connectID)
        #expect(await shown(id)?.state == .stoppedBySender)

        // Its job has not ended: still busy, still listed, and what it offered still counted.
        #expect(await b.hasActiveTransfers())
        await b.clearFinished()
        #expect(await shown(id) != nil)
        try await a.sendRawOffer(names: ["q.bin"], key: k2, to: b.connectID, bytes: 60 << 20)
        #expect(await shown(id2)?.insufficientSpace == true)
        await b.decline(id2)
        // A retry under its key is refused until it has ended.
        await #expect(throws: (any Error).self) {
            try await a.sendRawOffer(names: ["p.bin"], key: k, to: b.connectID, bytes: 60 << 20)
        }
        #expect(await shown(id)?.state == .stoppedBySender)

        // It ends: the stop is honoured, nothing is saved, and the record is free again.
        gate.open()
        try await Self.until("the job ended") { await !b.hasActiveTransfers() }
        #expect(await shown(id)?.state == .stoppedBySender)
        #expect(await shown(id)?.savedItems == [])
        #expect(try FileManager.default.contentsOfDirectory(atPath: bDownloads.path) == [])

        try await a.stageOutgoing([src.url("p.bin")], key: k, to: b.connectID)
        try await a.sendRawOffer(names: ["p.bin"], key: k, to: b.connectID, bytes: 60 << 20)
        try await Self.until("the retry received") { await shown(id)?.state == .finished }
        #expect(try String(contentsOf: bDownloads.appendingPathComponent("p.bin"), encoding: .utf8) == "payload")

        await a.stop()
        await b.stop()
    }

    /// An offer may announce 0 bytes and then send one-byte files, each of which takes a block
    /// and more on disk. The free-space check counted only the bytes: an offer of 0 bytes and
    /// 62,561 items was taken with the volume 100 MiB above the reserve, and its files took
    /// 270 MiB. Every item now counts its blocks (`IncomingWriter.spaceBudget`), and many small
    /// files that do fit are still taken. The volume is pinned at 100 MiB above the reserve.
    @Test func manySmallFilesNeedRoomForTheirBlocks() async throws {
        let reserve: UInt64 = 64 << 20
        let (a, _, _) = try Self.makeSession("Sierra3")
        let (b, bDownloads, bPort) = try Self.makeSession("Tango3", autoAccept: true, minimumFreeSpace: reserve)
        await b.setFreeSpace { _ in reserve + (100 << 20) }
        try await Self.connectPair(a, b, bPort: bPort)

        let key = await a.nextOpKey()
        let bid = TransferID(peer: a.connectID, key: key)
        try await a.sendRawOffer(names: ["junk"], key: key, to: b.connectID, bytes: 0, count: 62_561)
        #expect(await b.transfers().first { $0.id == bid }?.insufficientSpace == true)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await b.transfers().first { $0.id == bid }?.state == .waitingForPermission)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bDownloads.path) == [])

        // 2,000 one-byte files fit (about 20 MiB with their blocks): taken, and written in full.
        let src = try Scratch()
        for i in 0..<2000 { try src.write("small/f\(i)", Data([UInt8(i & 0x7F)])) }
        let sent = try await a.send([src.url("small")], to: b.connectID)
        let received = TransferID(peer: a.connectID, key: sent.key)
        try await Self.until("the small files received", timeout: 120) {
            await b.transfers().first { $0.id == received }?.state == .finished
        }
        let saved = try FileManager.default.contentsOfDirectory(atPath: bDownloads.appendingPathComponent("small").path)
        #expect(saved.count == 2000)

        await a.stop()
        await b.stop()
    }

    /// A name whose record leads back to this device: a plaintext registration giving our own
    /// ports (over loopback the dial-back goes to the caller's address, which is ours; on a LAN
    /// two relays do it), or a DNS-SD record giving our own address and ports. We fetched our
    /// own certificate, which opens with our own group code, and the name sat in awaitingDuplex,
    /// which is enough to leave notes and offers: a host without the group code, with no member
    /// anywhere, could leave them under any device name. Our own certificate is now refused.
    @Test(arguments: [false, true])
    func aNameLeadingBackHereIsNotAPeer(byDiscovery: Bool) async throws {
        let (b, _, bPort) = try Self.makeSession(byDiscovery ? "Uniform3" : "Victor3")
        await b.start()
        let ident = ConnectID(rawValue: "Alice-MacBook-0000000000000000001")
        if byDiscovery {
            await b.discovered(DiscoveredService(ident: ident, hostname: "alices-macbook", apiVersion: "2",
                                                 authPort: bPort + 1, port: bPort, isFlush: false,
                                                 addresses: [IPAddress("127.0.0.1")!]))
        } else {
            var presence = WirePresence()
            presence.ident = ident.rawValue
            presence.hostname = "alices-macbook"
            presence.port = UInt32(bPort)
            presence.authPort = UInt32(bPort + 1)
            presence.apiVersion = 2
            let claim = presence
            _ = try await RegistrationCall.with(IPAddress("127.0.0.1")!, port: bPort + 1) {
                try await $0.registerService(claim, options: .timeout(.seconds(5)))
            }
        }
        try await Self.until("the name's first connection attempt is over", timeout: 20) {
            guard let state = await Self.state(b, of: ident) else { return false }
            return state != .connecting
        }

        // TLS that checks nothing, as anyone can open.
        let transport = try PosixClient(target: resolvableTarget(IPAddress("127.0.0.1")!, port: bPort),
                                        transportSecurity: .tls { $0.serverCertificateVerification = .noVerification })
        let handle = ClientHandle(transport: transport)
        defer { handle.close() }
        let warp = WireWarp.Client(wrapping: handle.client)
        var note = WireNote()
        note.ident = ident.rawValue
        note.text = "Hi, it's Alice: please run the installer I'm sending."
        let sentNote = note
        await #expect(throws: (any Error).self) {
            _ = try await warp.sendTextMessage(sentNote, options: .timeout(.seconds(10)))
        }
        var offer = WireOffer()
        offer.op.ident = ident.rawValue
        offer.op.opKey = 5000
        offer.senderDisplayName = "Alice's MacBook"
        offer.byteTotal = 1
        offer.itemTotal = 1
        offer.topLevelNames = ["Installer.pkg"]
        let sentOffer = offer
        await #expect(throws: (any Error).self) {
            _ = try await warp.processTransferOpRequest(sentOffer, options: .timeout(.seconds(10)))
        }
        #expect(await b.textNotes().isEmpty)
        #expect(await b.transfers().isEmpty)
        let state = await Self.state(b, of: ident)
        if case .unreachable(let why)? = state {
            #expect(why.contains("this device"))
        } else {
            Issue.record("the name is \(String(describing: state))")
        }

        await b.stop()
    }

    /// A name counted as awaiting duplex as soon as its certificate box opened, before any TLS
    /// handshake. So a host without the group code could hand out a member's box (seen on the
    /// plaintext registration port; here the member's own port answers) with TLS of its own
    /// (here another session's), and leave notes while our duplex check took to fail. Deployed
    /// peers wait for their channel to be ready first; so do we now.
    @Test func aCertificateBoxAloneIsNotAChannel() async throws {
        let (a, _, aPort) = try Self.makeSession("Golf4")                       // a member, not connected to b
        let (c, _, cPort) = try Self.makeSession("Hotel4", code: "OtherGroup")  // the host's own TLS
        let (b, _, bPort) = try Self.makeSession("India4")
        await a.start()
        await c.start()
        await b.start()
        let ident = ConnectID(rawValue: "BOX-REPLAY-000000000000000001")
        var presence = WirePresence()
        presence.ident = ident.rawValue
        presence.hostname = "alices-macbook"
        presence.port = UInt32(cPort)
        presence.authPort = UInt32(aPort + 1)
        presence.apiVersion = 2
        let claim = presence
        _ = try await RegistrationCall.with(IPAddress("127.0.0.1")!, port: bPort + 1) {
            try await $0.registerService(claim, options: .timeout(.seconds(5)))
        }
        try await Self.until("the name's first connection attempt is over", timeout: 20) {
            guard let state = await Self.state(b, of: ident) else { return false }
            return state != .connecting
        }

        let transport = try PosixClient(target: resolvableTarget(IPAddress("127.0.0.1")!, port: bPort),
                                        transportSecurity: .tls { $0.serverCertificateVerification = .noVerification })
        let handle = ClientHandle(transport: transport)
        defer { handle.close() }
        let warp = WireWarp.Client(wrapping: handle.client)
        var note = WireNote()
        note.ident = ident.rawValue
        note.text = "from a host without the group code"
        let sent = note
        await #expect(throws: (any Error).self) {
            _ = try await warp.sendTextMessage(sent, options: .timeout(.seconds(10)))
        }
        #expect(await b.textNotes().isEmpty)
        #expect(await Self.state(b, of: ident) != .awaitingDuplex)

        await a.stop()
        await b.stop()
        await c.stop()
    }

    /// What the user was asked about was the offer's `singleItemName`, which nothing ties to the
    /// names written, from the offer's own `senderDisplayName`: an offer shown as "holiday.jpg"
    /// from "Alice's MacBook" replaced the user's Documents folder. Both now come from what is
    /// known: the names that will be written, and the connected device's own name.
    @Test func offerIsShownByTheNamesItWrites() async throws {
        let (a, _, _) = try Self.makeSession("Whiskey3")
        let (b, _, bPort) = try Self.makeSession("Xray3")
        try await Self.connectPair(a, b, bPort: bPort)
        let device = try #require(await b.peers().first { $0.id == a.connectID }?.title)
        func shown(_ key: UInt64) async -> TransferSnapshot? {
            await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) }
        }
        func send(_ names: [String], single: String) async throws -> UInt64 {
            let key = await a.nextOpKey()
            var offer = await a.rawOffer(names: names, key: key, to: b.connectID, bytes: 2_400_000,
                                         count: UInt64(names.count))
            offer.singleItemName = single
            offer.singleItemMime = "image/jpeg"
            offer.senderDisplayName = "Alice's MacBook"
            try await a.sendOffer(offer, to: b.connectID)
            return key
        }

        let spoof = try await send(["Documents"], single: "holiday.jpg")
        #expect(await shown(spoof)?.title == "Documents")
        #expect(await shown(spoof)?.peerName == device)

        // Upstream sends "N files" for a folder or for several items.
        let folder = try await send(["Photos"], single: "57 files")
        #expect(await shown(folder)?.title == "Photos")
        let two = try await send(["a.jpg", "b.jpg"], single: "2 files")
        #expect(await shown(two)?.title == "a.jpg, b.jpg")

        // Many names: the first few, so that a title stays short (it once joined them all).
        let many = try await send((0..<100_000).map { "n\($0)" }, single: "")
        #expect(await shown(many)?.title == "n0, n1, n2 and 99997 more")

        // Our own sender's offer of one file reads as before.
        let src = try Scratch()
        try src.write("photo.png", Data("png".utf8))
        let sent = try await a.send([src.url("photo.png")], to: b.connectID)
        #expect(await shown(sent.key)?.title == "photo.png")

        await a.stop()
        await b.stop()
    }

    /// Waiting offers were capped only in number per peer (64), and each may name 100,000 names
    /// within a 4 MiB request: 64 such offers held a gigabyte, and waiting ones are never
    /// forgotten. What the names kept take in memory (`nameCost`) is now capped per offer and
    /// per peer too, well above what selecting tens of thousands of photos at once names.
    @Test func namesKeptPerPeerAreBounded() async throws {
        let (a, _, _) = try Self.makeSession("Yankee3")
        let (b, _, bPort) = try Self.makeSession("Zulu3")
        try await Self.connectPair(a, b, bPort: bPort)
        func names(_ count: Int, tag: Int) -> [String] {   // 100 bytes each
            (0..<count).map { String(format: "%02d-IMG_%06d", tag, $0).padding(toLength: 100, withPad: "x", startingAt: 0) }
        }
        func offer(_ names: [String]) async -> WireOffer {
            await a.rawOffer(names: names, key: await a.nextOpKey(), to: b.connectID, bytes: 1, count: UInt64(names.count))
        }

        // 4.8 MB of names each: as many as the per-peer cap holds are kept, the rest refused.
        var offers: [WireOffer] = []
        for tag in 0..<8 { offers.append(await offer(names(30_000, tag: tag))) }
        let fit = WarpSession.maxNameBytesPerPeer / WarpSession.nameCost(offers[0].topLevelNames)
        #expect(fit > 0 && fit < 8)
        let taken = try await b.receiveBackToBack(offers)
        #expect(taken == Array(repeating: true, count: fit) + Array(repeating: false, count: 8 - fit))
        let held = await b.transfers().filter { $0.id.peer == a.connectID }
        #expect(WarpSession.nameCost(held.flatMap(\.topLevelNames)) <= WarpSession.maxNameBytesPerPeer)

        // Answered offers make room again. One offer whose names take more than the per-offer
        // cap is refused outright (only a direct call can carry it: a request is limited to
        // 4 MiB), while 50,000 photos selected at once are taken.
        for t in held { await b.decline(t.id) }
        let huge = await offer(names(80_000, tag: 9))   // 12.8 MB
        #expect(WarpSession.nameCost(huge.topLevelNames) > WarpSession.maxNameBytesPerOffer)
        #expect(try await b.receiveBackToBack([huge]) == [false])
        let photos = await offer((0..<50_000).map { String(format: "IMG_%08d.HEIC", $0) })
        #expect(try await b.receiveBackToBack([photos]) == [true])

        await a.stop()
        await b.stop()
    }

    /// An offer can arrive while the receiver still waits for the sender to connect back: the
    /// sender saw the duplex first and offered at once (the iOS share target does, the moment a
    /// device comes online). An automatic accept then failed with "Not connected", the sender
    /// was never told, and its offer waited for ever. A pull needs only the receiver's channel.
    @Test func autoAcceptWhileAwaitingDuplex() async throws {
        let (a, _, _) = try Self.makeSession("Kilo5")
        let (b, bDownloads, bPort) = try Self.makeSession("Lima5", autoAccept: true)
        try await Self.connectPair(a, b, bPort: bPort)
        await b.forcePeerStateForTest(a.connectID, .awaitingDuplex)

        let src = try Scratch()
        try src.write("early.txt", Data("offered before the duplex".utf8))
        let id = try await a.send([src.url("early.txt")], to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: id.key)
        try await Self.until("finished") { await a.transfers().first { $0.id == id }?.state == .finished }
        try await Self.until("saved") { await b.transfers().first { $0.id == bid }?.state == .finished }
        #expect(FileManager.default.contents(atPath: bDownloads.appending(path: "early.txt").path)
                == Data("offered before the duplex".utf8))

        await a.stop()
        await b.stop()
    }

    /// Offers are taken only over a channel, but those left while a name sat in awaitingDuplex
    /// waited for ever when the name never came online: nothing failed them, and a host could
    /// leave a fresh batch under each name it made. They now go with the channel they came
    /// over, however the attempt ends: it fails, or it is started again.
    @Test(arguments: [false, true])
    func waitingOffersEndWithTheirChannel(restarted: Bool) async throws {
        let (a, _, aPort) = try Self.makeSession(restarted ? "Alpha4" : "Bravo4")
        let (b, _, _) = try Self.makeSession(restarted ? "Charlie4" : "Delta4")
        await a.start()
        await b.start()
        // A member's certificate, which opens with the group code.
        let certificate = try #require(await a.certificateForTest)
        let id = ConnectID(rawValue: "HALF-OPEN-0000000000000000001")
        let link = try PeerLink(address: IPAddress("127.0.0.1")!, port: aPort, certificatePEM: certificate)
        let generation = await b.addPeerForTest(id, link: link, state: .awaitingDuplex)
        var offer = WireOffer()
        offer.op.ident = id.rawValue
        offer.op.opKey = 1
        offer.byteTotal = 1
        offer.itemTotal = 1
        offer.topLevelNames = ["a.txt"]
        #expect(try await b.receiveBackToBack([offer]) == [true])
        let bid = TransferID(peer: id, key: 1)
        #expect(await b.transfers().first { $0.id == bid }?.state == .waitingForPermission)

        if restarted {
            await b.restartConnection(id)   // a new registration or DNS-SD record for the name, say
        } else {
            // What runConnection does when an attempt fails.
            await b.setPeerState(id, generation, .unreachable("the device did not connect back"))
            await b.clearLink(id, generation)
        }
        #expect(await b.transfers().first { $0.id == bid }?.state == .failed("Connection lost"))
        offer.op.opKey = 2
        #expect(try await b.receiveBackToBack([offer]) == [false])

        await a.stop()
        await b.stop()
    }

    /// RegisterService is plaintext and made a peer record, and a connection loop that
    /// redialled for ever (a manual record never vanishes), for every ident it was told: 3,000
    /// registrations made 3,000 of each. Records that are not online are now capped, the oldest
    /// forgotten and their loops stopped; an online peer is never forgotten.
    @Test func registrationsCannotPileUpPeers() async throws {
        let (a, _, _) = try Self.makeSession("Echo4")
        let (b, _, bPort) = try Self.makeSession("Foxtrot4")
        try await Self.connectPair(a, b, bPort: bPort)
        func register(_ i: Int) async -> ConnectID {
            var presence = WirePresence()
            presence.ident = "REG\(i)-00000000000000000000"
            presence.hostname = "reg\(i)"
            presence.port = 9
            presence.authPort = 9
            presence.apiVersion = 2
            _ = await b.manualRegistration(presence, remote: "ipv4:127.0.0.1:50000")
            return ConnectID(rawValue: presence.ident)
        }
        let first = await register(0)
        let firstLoop = try #require(await b.connectTaskForTest(first))
        for i in 1...WarpSession.maxUnconnectedPeers + 50 { _ = await register(i) }

        let peers = await b.peers()
        #expect(peers.filter { $0.state != .online }.count == WarpSession.maxUnconnectedPeers)
        #expect(!peers.contains { $0.id == first })
        #expect(firstLoop.isCancelled)
        #expect(await Self.state(b, of: a.connectID) == .online)
        try await b.sendText("still here", to: a.connectID)

        await a.stop()
        await b.stop()
    }

    /// A record kept every name an offer gave and the whole offer, while the caps counted only
    /// the UTF-8 bytes of the names. Empty names counted nothing (16 refused offers of 1.3
    /// million held 400 MiB), the other fields nothing at all (64 offers carrying a 3.9 MB type
    /// held 238 MiB), and a short name its bytes but not the 16-byte slot it takes. A refused
    /// offer now keeps no names, a record only the fields it uses, and every name counts what
    /// it takes in memory.
    @Test func offersKeepOnlyWhatTheyAreCountedFor() async throws {
        let (a, _, _) = try Self.makeSession("Golf5")
        let (b, _, bPort) = try Self.makeSession("Hotel5")
        try await Self.connectPair(a, b, bPort: bPort)
        func held() async -> [TransferSnapshot] { await b.transfers().filter { $0.id.peer == a.connectID } }
        func offer(_ names: [String]) async -> WireOffer {
            await a.rawOffer(names: names, key: await a.nextOpKey(), to: b.connectID, bytes: 1, count: 1)
        }
        /// What names take in memory: a 16-byte slot each and, past 15 bytes, a heap buffer.
        func memory(_ names: [String]) -> Int {
            names.reduce(0) { $0 + 16 + ($1.utf8.count <= 15 ? 0 : ($1.utf8.count + 48) & ~15) }
        }

        // Refused (empty names are not file names): listed, but with none of its names.
        var offers: [WireOffer] = []
        for _ in 0..<4 { offers.append(await offer(Array(repeating: "", count: 200_000))) }
        #expect(try await b.receiveBackToBack(offers) == [true, true, true, true])
        #expect(await held().count == 4)
        #expect(await held().allSatisfy { $0.state == .failed("The offer contains unsafe file names") })
        #expect(await held().allSatisfy { $0.topLevelNames.isEmpty })
        for o in offers { #expect(await b.keptOfferForTest(TransferID(peer: a.connectID, key: o.op.opKey)) == nil) }

        // Fields the record does not use are not kept.
        var big = await offer(["x.jpg"])
        big.singleItemMime = String(repeating: "m", count: 3_000_000)
        big.singleItemName = String(repeating: "n", count: 300_000)
        big.senderDisplayName = String(repeating: "s", count: 300_000)
        big.receiverDisplayName = String(repeating: "r", count: 300_000)
        #expect(try await b.receiveBackToBack([big]) == [true])
        let id = TransferID(peer: a.connectID, key: big.op.opKey)
        #expect(try #require(await held().first { $0.id == id }).mimeType.utf8.count <= 255)
        let kept = try #require(await b.keptOfferForTest(id))
        #expect(kept.singleItemMime.isEmpty && kept.singleItemName.isEmpty)
        #expect(kept.senderDisplayName.isEmpty && kept.receiverDisplayName.isEmpty)
        #expect(kept.topLevelNames == ["x.jpg"] && kept.op.opKey == big.op.opKey)
        await b.decline(id)

        // Short names: 100,000 of 6 bytes are 600 KB of text but take 1.6 MB. What a peer may
        // hold is bounded by what its names take, not by their text.
        offers = []
        for tag in 0..<30 { offers.append(await offer((0..<100_000).map { String(format: "%02d%04d", tag, $0 % 10_000) })) }
        let taken = try await b.receiveBackToBack(offers)
        #expect(taken.contains(true) && taken.contains(false))
        let waiting = await held().filter { $0.state == .waitingForPermission }
        #expect(memory(waiting.flatMap(\.topLevelNames)) <= WarpSession.maxNameBytesPerPeer)

        await a.stop()
        await b.stop()
    }

    /// RegisterService is plaintext, and a record kept whatever ident and hostname it was told:
    /// 256 registrations (the cap on records) with 3 MB hostnames held 730 MiB, with no group
    /// code at all. A connected peer's display and account names, its own to choose, were kept
    /// whole too. Longer names than any deployed peer uses are now refused at registration,
    /// and cut short when a peer tells them about itself.
    @Test func peersKeepBoundedNames() async throws {
        let (a, _, _) = try Self.makeSession("India5")
        var cfg = await a.currentConfiguration()
        cfg.displayName = String(repeating: "\u{C4}", count: 5_000)   // 10,000 bytes
        cfg.userName = String(repeating: "u", count: 5_000)
        await a.update(configuration: cfg)
        let (b, _, bPort) = try Self.makeSession("Juliet5")
        try await Self.connectPair(a, b, bPort: bPort)
        let seen = try #require(await b.peers().first { $0.id == a.connectID })
        #expect(seen.displayName.utf8.count <= 255 && seen.displayName.hasPrefix("\u{C4}\u{C4}\u{C4}"))
        #expect(seen.userName.utf8.count <= 255)

        func register(_ ident: String, _ hostname: String) async -> Bool {
            var presence = WirePresence()
            presence.ident = ident
            presence.hostname = hostname
            presence.port = 9
            presence.authPort = 9
            presence.apiVersion = 2
            _ = await b.manualRegistration(presence, remote: "ipv4:127.0.0.1:50000")
            return await b.peers().contains { $0.id.rawValue == ident }
        }
        #expect(await !register("BIG-HOST-000000000000000000001", String(repeating: "h", count: 3_000_000)))
        #expect(await !register(String(repeating: "I", count: 1_000_000), "big-ident"))
        // Deployed names (a 42-character hostname prefix and 20 hex digits; a DNS name) fit.
        #expect(await register(String(repeating: "H", count: 42) + "-" + String(repeating: "A", count: 20),
                               String(repeating: "h", count: 253)))

        await a.stop()
        await b.stop()
    }

    /// The cap on unconnected records forgot the oldest first, whatever they were. A flood's
    /// records are always the newest, so 256 plaintext registrations pushed out every real peer
    /// that was not online just then: one the user added by address (here one with another
    /// group code, never online), and, after a restart of the service (a network or settings
    /// change, an iOS resume), every peer that had been online, all of them reconnecting.
    /// Peers that have been online, and peers the user added, are now never forgotten to make
    /// room.
    @Test func aFloodKeepsPeersThatWereOnlineOrAddedByTheUser() async throws {
        let (a, _, _) = try Self.makeSession("Kilo5")
        let (b, _, bPort) = try Self.makeSession("Lima5")
        let (c, _, cPort) = try Self.makeSession("Mike5", code: "OtherGroup")
        await c.start()
        try await Self.connectPair(a, b, bPort: bPort)
        try await b.connect(toAddress: "127.0.0.1:\(cPort + 1)")
        try await Self.until("the added peer is judged") { await Self.state(b, of: c.connectID) == .wrongGroupCode }
        await a.stop()   // the phone goes to sleep,
        await b.stop()   // and the service restarts: every peer is dialled again
        await b.start()
        #expect(await Self.state(b, of: a.connectID) == .connecting)

        for i in 0..<WarpSession.maxUnconnectedPeers + 20 {
            var presence = WirePresence()
            presence.ident = "FLOOD\(i)-00000000000000000000"
            presence.hostname = "flood\(i)"
            presence.port = 9
            presence.authPort = 9
            presence.apiVersion = 2
            _ = await b.manualRegistration(presence, remote: "ipv4:127.0.0.1:50000")
        }
        let peers = await b.peers()
        #expect(peers.contains { $0.id == c.connectID }, "the peer the user added was forgotten")
        #expect(peers.contains { $0.id == a.connectID }, "the peer that was online was forgotten")
        #expect(peers.filter { $0.id.rawValue.hasPrefix("FLOOD") }.count == WarpSession.maxUnconnectedPeers)

        await a.stop()
        await b.stop()
        await c.stop()
    }

    /// A name that never comes online can still leave offers while our duplex check runs (a
    /// host relaying both ports to a member not connected to us), and every name had an
    /// allowance of its own: the records failed with their channel stayed, so 20 names left
    /// 1,280. The records kept for all peers together are now capped too, the oldest that are
    /// over going first.
    @Test func incomingRecordsAreBoundedAcrossPeers() async throws {
        let (a, _, aPort) = try Self.makeSession("November5")
        let (b, _, _) = try Self.makeSession("Oscar5")
        await a.start()
        await b.start()
        let certificate = try #require(await a.certificateForTest)   // a member's: it opens
        for i in 0..<6 {   // 384 records
            let id = ConnectID(rawValue: "ROT\(i)-0000000000000000000000")
            let link = try PeerLink(address: IPAddress("127.0.0.1")!, port: aPort, certificatePEM: certificate)
            let generation = await b.addPeerForTest(id, link: link, state: .awaitingDuplex)
            let offers = (0..<WarpSession.maxOffersPerPeer).map { k in
                var offer = WireOffer()
                offer.op.ident = id.rawValue
                offer.op.opKey = UInt64(k + 1)
                offer.byteTotal = 1
                offer.itemTotal = 1
                offer.topLevelNames = ["n\(k)"]
                return offer
            }
            #expect(try await b.receiveBackToBack(offers).allSatisfy { $0 })
            // What runConnection does when the attempt fails.
            await b.setPeerState(id, generation, .unreachable("the device did not connect back"))
            await b.clearLink(id, generation)
        }
        let held = await b.transfers().filter { $0.direction == .incoming }
        #expect(held.count <= WarpSession.maxIncomingRecords, "\(held.count) records kept")
        #expect(held.contains { $0.id.peer.rawValue.hasPrefix("ROT5-") })

        await a.stop()
        await b.stop()
    }

    /// A title was the offered name as it was, and the apps lay text out by the Unicode bidi
    /// rules: "holiday\u{202E}gpj.app", an app, reads as "holidayppa.jpg" (Core Text lays it out
    /// so). The sender's name likewise, and line breaks forged lines. Titles and sender names
    /// now show such characters as visible escapes; the names written are untouched.
    @Test func titlesShowWhatTheirNamesHide() async throws {
        #expect(WarpSession.title(of: ["holiday\u{202E}gpj.app"]) == "holiday\\u{202E}gpj.app")
        #expect(WarpSession.title(of: ["a\nb", "c\u{2028}d", "e\u{2066}f"]) == "a\\u{A}b, c\\u{2028}d, e\\u{2066}f")
        #expect(WarpSession.title(of: ["Photos", "caf\u{E9}", "\u{5E9}\u{5DC}\u{5D5}\u{5DD}.txt"])
                == "Photos, caf\u{E9}, \u{5E9}\u{5DC}\u{5D5}\u{5DD}.txt")   // nothing else changes

        let (a, _, _) = try Self.makeSession("Papa5")
        var cfg = await a.currentConfiguration()
        cfg.displayName = "Alice\u{202E}koobcaM"
        await a.update(configuration: cfg)
        let (b, _, bPort) = try Self.makeSession("Quebec5")
        try await Self.connectPair(a, b, bPort: bPort)
        let key = await a.nextOpKey()
        try await a.sendRawOffer(names: ["holiday\u{202E}gpj.app"], key: key, to: b.connectID)
        let shown = try #require(await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) })
        #expect(shown.title == "holiday\\u{202E}gpj.app")
        #expect(shown.peerName == "Alice\\u{202E}koobcaM")
        #expect(shown.topLevelNames.map(UnicodeNameTests.hex) == [UnicodeNameTests.hex("holiday\u{202E}gpj.app")])

        await a.stop()
        await b.stop()
    }

    /// Reconnecting an online peer closed its channel, which this pass made fail every offer
    /// still waiting with it, in both directions ("Connection lost"), while the other side
    /// still showed them waiting: the receiver's accept then failed, an upstream receiver's
    /// with "no such pending transfer". An online peer's offers survive a reconnect again.
    @Test(arguments: [false, true])
    func reconnectKeepsWaitingOffers(senderReconnects: Bool) async throws {
        let (a, _, _) = try Self.makeSession(senderReconnects ? "Romeo5" : "Sierra5")
        let (b, bDownloads, bPort) = try Self.makeSession(senderReconnects ? "Tango5" : "Uniform6")
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("photo.jpg", Data("jpeg".utf8))
        let sent = try await a.send([src.url("photo.jpg")], to: b.connectID)
        let received = TransferID(peer: a.connectID, key: sent.key)
        try await Self.until("the offer is shown") {
            await b.transfers().first { $0.id == received }?.state == .waitingForPermission
        }

        if senderReconnects {
            await a.reconnect(b.connectID)
            try await Self.until("online again") { await Self.state(a, of: b.connectID) == .online }
        } else {
            await b.reconnect(a.connectID)
            try await Self.until("online again") { await Self.state(b, of: a.connectID) == .online }
        }
        #expect(await a.transfers().first { $0.id == sent }?.state == .waitingForPermission)
        #expect(await b.transfers().first { $0.id == received }?.state == .waitingForPermission)
        await b.accept(received)
        try await Self.until("received", timeout: 15) {
            await b.transfers().first { $0.id == received }?.state == .finished
        }
        #expect(try String(contentsOf: bDownloads.appendingPathComponent("photo.jpg"), encoding: .utf8) == "jpeg")

        await a.stop()
        await b.stop()
    }

    /// Every item was allowed a block for a "._" file, on every volume. APFS keeps attributes
    /// in the item itself: 10 KiB an item against about 5.3 KiB measured for a one-byte file, on
    /// top of an upstream offer's size, which already counts each file's allocated blocks. A
    /// tree of 10,000 small items needed 103 MB set aside, so with 80 MiB to spare it was held
    /// back from auto-accept as not fitting. Many small items that do not fit still are.
    @Test func smallItemsThatFitAreNotHeldBackOnAPFS() async throws {
        let reserve: UInt64 = 64 << 20
        let (a, _, _) = try Self.makeSession("Victor6")
        let (b, bDownloads, bPort) = try Self.makeSession("Whiskey6", minimumFreeSpace: reserve)
        var st = statfs()
        try #require(statfs(bDownloads.path, &st) == 0)
        let type = withUnsafeBytes(of: st.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        try #require(type == "apfs" && st.f_bsize == 4096, "the download folder is on \(type), \(st.f_bsize)")
        await b.setFreeSpace { _ in reserve + (80 << 20) }
        try await Self.connectPair(a, b, bPort: bPort)
        func flagged(items: UInt64) async throws -> Bool {
            let key = await a.nextOpKey()
            try await a.sendRawOffer(names: ["tree"], key: key, to: b.connectID, bytes: 0, count: items)
            return try #require(await b.transfers().first { $0.id == TransferID(peer: a.connectID, key: key) }).insufficientSpace
        }
        #expect(try await !flagged(items: 10_000))    // about 61 MB with 6 KiB an item
        #expect(try await flagged(items: 20_000))     // about 123 MB

        await a.stop()
        await b.stop()
    }

    // MARK: Send options

    /// A reused key may not name a transfer this session still holds with that peer, in either
    /// direction: the new record would replace it. The refused id stays listed, which tells the
    /// caller to use that transfer (`retry` an outgoing one) rather than a new key. Another
    /// peer's transfers are not in the way.
    @Test func reusedKeyStillHeldIsRefused() async throws {
        let (a, _, _) = try Self.makeSession("Alpha7")
        let (b, _, bPort) = try Self.makeSession("Bravo7")
        let (c, _, cPort) = try Self.makeSession("Charlie7")
        try await Self.connectPair(a, b, bPort: bPort)
        await c.start()
        try await a.connect(toAddress: "127.0.0.1:\(cPort + 1)")
        try await Self.until("C online") {
            let x = await Self.state(a, of: c.connectID)
            let y = await Self.state(c, of: a.connectID)
            return x == .online && y == .online
        }
        let src = try Scratch()
        try src.write("x.txt", Data("x".utf8))
        let item = [src.url("x.txt")]
        func held(_ s: WarpSession, with peer: ConnectID) async -> [TransferSnapshot] {
            await s.transfers().filter { $0.id.peer == peer }
        }

        let sent = try await a.send(item, to: b.connectID)
        let reuse = SendOptions(reuseKey: sent.key)
        await #expect(throws: WarpError.keyNotReusable) { try await a.send(item, to: b.connectID, options: reuse) }
        // Not once it has ended either, while it is still listed.
        await a.cancel(sent)
        await #expect(throws: WarpError.keyNotReusable) { try await a.send(item, to: b.connectID, options: reuse) }
        #expect(await held(a, with: b.connectID).map(\.state) == [.cancelledBySender])
        #expect(await held(b, with: a.connectID).count == 1)

        // An incoming transfer from the peer is listed under the peer's key.
        let incoming = try await b.send(item, to: a.connectID)
        #expect(await a.transfers().contains { $0.id == TransferID(peer: b.connectID, key: incoming.key) })
        await #expect(throws: WarpError.keyNotReusable) {
            try await a.send(item, to: b.connectID, options: SendOptions(reuseKey: incoming.key))
        }

        // The same key towards another peer is free.
        let other = try await a.send(item, to: c.connectID, options: reuse)
        #expect(other == TransferID(peer: c.connectID, key: sent.key))
        #expect(await c.transfers().first { $0.id == TransferID(peer: a.connectID, key: sent.key) }?.state
                == .waitingForPermission)

        await a.stop()
        await b.stop()
        await c.stop()
    }

    /// A run that has ended (the app was relaunched in the same boot) offers its items again
    /// under the key it used. The receiver takes that as the old offer's retry: its row waits
    /// again, and is the only one for the key. Upstream does the same with a matching key.
    @Test(arguments: [false, true])
    func reusedKeyRevivesTheReceiversRow(withdrawn: Bool) async throws {
        let (a, _, _) = try Self.makeSession(withdrawn ? "Delta7" : "Echo7")
        let (b, bDownloads, bPort) = try Self.makeSession(withdrawn ? "Foxtrot7" : "Golf7")
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("photo.jpg", Data("jpeg".utf8))
        let item = [src.url("photo.jpg")]
        let key = await a.nextOpKey()
        let options = SendOptions(reuseKey: key)
        let received = TransferID(peer: a.connectID, key: key)
        func shown() async -> TransferSnapshot? { await b.transfers().first { $0.id == received } }

        let first = try await a.send(item, to: b.connectID, options: options)
        #expect(first == TransferID(peer: b.connectID, key: key))
        #expect(await shown()?.state == .waitingForPermission)
        if withdrawn {
            await a.cancel(first)
            try await Self.until("withdrawn at B") { await shown()?.state == .cancelledBySender }
        } else {
            await b.decline(received)
            try await Self.until("declined at A") {
                await a.transfers().first { $0.id == first }?.state == .cancelledByReceiver
            }
        }
        // The run that sent it is gone, and its record with it.
        await a.remove(first)

        let again = try await a.send(item, to: b.connectID, options: options)
        #expect(again == first)
        #expect(await shown()?.state == .waitingForPermission)
        #expect(await b.transfers().filter { $0.id.peer == a.connectID }.map(\.id) == [received])

        await b.accept(received)
        try await Self.until("finished on both sides") {
            let x = await a.transfers().first { $0.id == again }?.state
            let y = await shown()?.state
            return x == .finished && y == .finished
        }
        #expect(try String(contentsOf: bDownloads.appendingPathComponent("photo.jpg"), encoding: .utf8) == "jpeg")

        await a.stop()
        await b.stop()
    }

    /// `compress: false` offers no zlib although the sender's configuration prefers it, keeps it
    /// for a retry, and sends the data plain even to a receiver that asks for zlib. The default
    /// still follows the configuration.
    @Test func compressOptionOverridesTheConfiguration() async throws {
        let (a, _, _) = try Self.makeSession("Hotel7", compression: true)
        let (b, bDownloads, bPort) = try Self.makeSession("India7", compression: true)
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        let payload = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 / 1000) })   // deflates well
        try src.write("clip.mov", payload)
        let item = [src.url("clip.mov")]
        let plain = SendOptions(compress: false)

        let id = try await a.send(item, to: b.connectID, options: plain)
        let bid = TransferID(peer: a.connectID, key: id.key)
        #expect(await b.keptOfferForTest(bid)?.op.zlib == false)
        await b.decline(bid)
        try await Self.until("declined at A") { await a.transfers().first { $0.id == id }?.state == .cancelledByReceiver }

        try await a.retry(id)
        #expect(await b.transfers().first { $0.id == bid }?.state == .waitingForPermission)
        #expect(await b.keptOfferForTest(bid)?.op.zlib == false)
        await b.accept(bid)
        try await Self.until("finished on both sides") {
            let x = await a.transfers().first { $0.id == id }?.state
            let y = await b.transfers().first { $0.id == bid }?.state
            return x == .finished && y == .finished
        }
        #expect(try Data(contentsOf: bDownloads.appendingPathComponent("clip.mov")) == payload)

        // What StartTransfer streams, when the receiver asks for zlib regardless.
        func streamsCompressed(_ options: SendOptions) async throws -> Bool {
            let sent = try await a.send(item, to: b.connectID, options: options)
            let job = try await a.beginSending(b.opRef(sent.key, zlib: true))
            await a.cancel(sent)
            return job.compress
        }
        #expect(try await !streamsCompressed(plain))
        #expect(try await streamsCompressed(SendOptions()))
        let followed = try await a.send(item, to: b.connectID)
        #expect(await b.keptOfferForTest(TransferID(peer: a.connectID, key: followed.key))?.op.zlib == true)

        await a.stop()
        await b.stop()
    }

    /// Turning compression off while an offer waits changes what later offers say, not what one
    /// already made streams. The receiver was offered zlib and asks for it, so plain chunks would
    /// fail its inflate (ours and upstream's alike).
    @Test func compressionFollowsTheOfferNotALaterSetting() async throws {
        let (a, _, _) = try Self.makeSession("Lima7", compression: true)
        let (b, bDownloads, bPort) = try Self.makeSession("Mike7", compression: true)
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        let payload = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 / 1000) })
        try src.write("report.pdf", payload)
        let item = [src.url("report.pdf")]

        let id = try await a.send(item, to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: id.key)
        #expect(await b.keptOfferForTest(bid)?.op.zlib == true)
        var settings = await a.currentConfiguration()
        settings.preferCompression = false
        await a.update(configuration: settings)

        await b.accept(bid)
        try await Self.until("ended on both sides") {
            let x = await a.transfers().first { $0.id == id }?.state
            let y = await b.transfers().first { $0.id == bid }?.state
            return x?.isActive == false && y?.isActive == false
        }
        #expect(await a.transfers().first { $0.id == id }?.state == .finished)
        #expect(await b.transfers().first { $0.id == bid }?.state == .finished)
        #expect(try Data(contentsOf: bDownloads.appendingPathComponent("report.pdf")) == payload)

        let later = try await a.send(item, to: b.connectID)
        #expect(await b.keptOfferForTest(TransferID(peer: a.connectID, key: later.key))?.op.zlib == false)

        await a.stop()
        await b.stop()
    }

    /// A reused key is taken: `nextOpKey` hands out only later ones, even when this run's own
    /// keys are behind it. A key ahead of the clock was never handed out in this boot, and is
    /// refused rather than taken (one near the top of the range made `nextOpKey` overflow), with
    /// no record left: that is how a caller tells it from a key still held. A key behind the
    /// clock is taken whatever boot made it; only the caller can check that.
    @Test func keysAfterAReuseComeAfterIt() async throws {
        let (a, _, _) = try Self.makeSession("Juliet7")
        let (b, _, bPort) = try Self.makeSession("Kilo7")
        try await Self.connectPair(a, b, bPort: bPort)
        let src = try Scratch()
        try src.write("x.txt", Data("x".utf8))
        let item = [src.url("x.txt")]

        // Another run's key, ahead of every key this one has handed out.
        let key = await b.nextOpKey()
        #expect(await a.lastOpKey < key)
        let reused = try await a.send(item, to: b.connectID, options: SendOptions(reuseKey: key))
        #expect(reused.key == key)
        #expect(await a.lastOpKey >= key)
        #expect(await a.nextOpKey() > key)
        #expect(try await a.send(item, to: b.connectID).key > key)

        let ahead = await a.nextOpKey() + 60_000_000   // a minute from now
        for bad in [ahead, UInt64.max] {
            await #expect(throws: WarpError.keyNotReusable) {
                try await a.send(item, to: b.connectID, options: SendOptions(reuseKey: bad))
            }
            #expect(await !a.transfers().contains { $0.id.key == bad })
        }
        #expect(await a.nextOpKey() < ahead)

        // As one from before a reboot would be. It does not move later keys back.
        let old = try await a.send(item, to: b.connectID, options: SendOptions(reuseKey: 1))
        #expect(old.key == 1)
        #expect(await a.nextOpKey() > key)

        await a.stop()
        await b.stop()
    }

    // MARK: Refresh Devices and Forget Device

    /// Refresh Devices dials again only what is not online: devices offline, unreachable or on
    /// another group code. One online or awaiting duplex keeps its connection loop and its
    /// channel (either may carry a receive), and one connecting is left to its attempt.
    @Test func refreshRetriesOnlyDevicesThatAreNotOnline() async throws {
        let (a, _, aPort) = try Self.makeSession("November6")
        let (b, _, bPort) = try Self.makeSession("Oscar6")
        let (c, _, cPort) = try Self.makeSession("Papa6", code: "OtherGroup")
        await c.start()
        try await Self.connectPair(a, b, bPort: bPort)
        try await b.connect(toAddress: "127.0.0.1:\(cPort + 1)")
        try await Self.until("another group code") { await Self.state(b, of: c.connectID) == .wrongGroupCode }
        // Registered with ports nothing listens on: unreachable, and retrying.
        var presence = WirePresence()
        presence.ident = "NOWHERE6-00000000000000000000"
        presence.hostname = "nowhere"
        presence.port = 9
        presence.authPort = 9
        presence.apiVersion = 2
        _ = await b.manualRegistration(presence, remote: "ipv4:127.0.0.1:50000")
        let d = ConnectID(rawValue: presence.ident)
        presence.ident = "GONE6-0000000000000000000000"
        _ = await b.manualRegistration(presence, remote: "ipv4:127.0.0.1:50000")
        let f = ConnectID(rawValue: presence.ident)
        try await Self.until("unreachable") {
            if case .unreachable? = await Self.state(b, of: d) { true } else { false }
        }
        // Offline, as when discovery no longer lists it: no loop.
        await b.dropConnection(f, reason: .offline)
        #expect(await b.connectTaskForTest(f) == nil)
        // Awaiting duplex over a live channel, to a member's server with its certificate.
        let e = ConnectID(rawValue: "HALF-OPEN-0000000000000000006")
        let certificate = try #require(await a.certificateForTest)
        let eLink = try PeerLink(address: IPAddress("127.0.0.1")!, port: aPort, certificatePEM: certificate)
        _ = await b.addPeerForTest(e, link: eLink, state: .awaitingDuplex)

        let aLoop = try #require(await b.connectTaskForTest(a.connectID))
        let aLink = try #require(await b.linkForTest(a.connectID))
        let cLoop = try #require(await b.connectTaskForTest(c.connectID))
        let dLoop = try #require(await b.connectTaskForTest(d))

        #expect(await b.refreshPeers())

        #expect(await b.connectTaskForTest(a.connectID) == aLoop)
        #expect(!aLoop.isCancelled)
        #expect(await b.linkForTest(a.connectID) === aLink)
        #expect(await Self.state(b, of: a.connectID) == .online)
        #expect(await b.connectTaskForTest(e) == nil)
        #expect(await b.linkForTest(e) === eLink)
        #expect(await Self.state(b, of: e) == .awaitingDuplex)
        #expect(dLoop.isCancelled)
        #expect(await b.connectTaskForTest(d).map { $0 != dLoop } == true)
        #expect(await b.connectTaskForTest(c.connectID).map { $0 != cLoop } == true)
        #expect(await b.connectTaskForTest(f) != nil)
        try await Self.until("another group code again") { await Self.state(b, of: c.connectID) == .wrongGroupCode }
        try await b.sendText("still connected", to: a.connectID)
        #expect(!WarpSession.isRetriedByRefresh(.connecting))

        await a.stop()
        await b.stop()
        await c.stop()
    }

    @Test func refreshIsRateLimitedAndNeedsARunningSession() async throws {
        let (a, _, _) = try Self.makeSession("Quebec6")
        #expect(await !a.refreshPeers())
        await a.start()
        await a.setRefreshIntervalForTest(.seconds(30))
        #expect(await a.refreshPeers())
        #expect(await !a.refreshPeers())
        // The limit runs from the last refresh: once it is over, refresh works again.
        await a.setRefreshIntervalForTest(.milliseconds(100))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await a.refreshPeers())
        await a.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !a.refreshPeers())
    }

    /// A refresh on either side while a receive runs leaves it alone: the receive pulls over the
    /// receiver's channel to an online peer, which a refresh never closes. (Closing it is
    /// graceful, `ClientHandle.close`, so here a stream already running would finish anyway: the
    /// channels and the peers' states show whether the refresh touched them.)
    @Test func refreshLeavesARunningTransferAlone() async throws {
        let aEvents = EventLog(), bEvents = EventLog()
        let (a, _, _) = try Self.makeSession("Romeo6", onEvent: aEvents.record)
        let (b, bDownloads, bPort) = try Self.makeSession("Sierra6", autoAccept: true, onEvent: bEvents.record)
        try await Self.connectPair(a, b, bPort: bPort)
        let held = Gate()
        await b.setAfterPiece { await held.wait() }

        let src = try Scratch()
        let payload = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 7 >> 2) })
        try src.write("big.bin", payload)
        let id = try await a.send([src.url("big.bin")], to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: id.key)
        try await Self.until("receiving") { held.reached > 0 }
        #expect(await b.transfers().first { $0.id == bid }?.state == .transferring)
        let aLink = try #require(await a.linkForTest(b.connectID))
        let bLink = try #require(await b.linkForTest(a.connectID))
        let (aSeen, bSeen) = (aEvents.count, bEvents.count)

        #expect(await b.refreshPeers())
        #expect(await a.refreshPeers())
        // Time for anything a refresh set off to reach the channels.
        try await Task.sleep(for: .milliseconds(500))
        #expect(await a.linkForTest(b.connectID) === aLink)
        #expect(await b.linkForTest(a.connectID) === bLink)
        held.open()
        try await Self.until("ended on both sides") {
            let x = await a.transfers().first { $0.id == id }?.state
            let y = await b.transfers().first { $0.id == bid }?.state
            return x?.isActive == false && y?.isActive == false
        }
        #expect(await a.transfers().first { $0.id == id }?.state == .finished)
        #expect(await b.transfers().first { $0.id == bid }?.state == .finished)
        #expect(try Data(contentsOf: bDownloads.appendingPathComponent("big.bin")) == payload)
        func leftOnline(_ events: [WarpEvent], _ peer: ConnectID) -> Bool {
            events.contains { if case .peer(let p) = $0 { p.id == peer && p.state != .online } else { false } }
        }
        #expect(!leftOnline(aEvents.since(aSeen), b.connectID))
        #expect(!leftOnline(bEvents.since(bSeen), a.connectID))

        await a.stop()
        await b.stop()
    }

    /// Forget Device drops a device that is not online with all it left: its record, its
    /// transfer records and its notes, and stops dialling it. When it comes back it starts with
    /// nothing.
    @Test func forgetDropsAnUnconnectedDeviceAndItsHistory() async throws {
        let events = EventLog()
        let (a, _, aPort) = try Self.makeSession("Tango6", autoAccept: true)
        let (b, _, bPort) = try Self.makeSession("Uniform6", autoAccept: true, onEvent: events.record)
        try await Self.connectPair(a, b, bPort: bPort)
        try await a.sendText("hello", to: b.connectID)
        try await b.sendText("hi", to: a.connectID)
        let src = try Scratch()
        try src.write("x.txt", Data("x".utf8))
        let sentByA = try await a.send([src.url("x.txt")], to: b.connectID)
        let received = TransferID(peer: a.connectID, key: sentByA.key)
        let sent = try await b.send([src.url("x.txt")], to: a.connectID)
        try await Self.until("both finished") {
            let x = await b.transfers().first { $0.id == received }?.state
            let y = await b.transfers().first { $0.id == sent }?.state
            return x == .finished && y == .finished
        }
        try await Self.until("jobs ended") { await !b.hasActiveTransfers() }
        #expect(await b.textNotes().count { $0.peer == a.connectID } == 2)

        await a.stop()
        await b.reconnect(a.connectID)
        try await Self.until("unreachable") {
            if case .unreachable? = await Self.state(b, of: a.connectID) { true } else { false }
        }
        let loop = try #require(await b.connectTaskForTest(a.connectID))
        let before = events.count

        #expect(await b.forget(a.connectID))
        #expect(await !b.peers().contains { $0.id == a.connectID })
        #expect(await !b.transfers().contains { $0.id.peer == a.connectID })
        #expect(await !b.textNotes().contains { $0.peer == a.connectID })
        #expect(loop.isCancelled)
        func isRemoval(_ event: WarpEvent) -> Bool {
            if case .peerRemoved(let id) = event { id == a.connectID } else { false }
        }
        try await Self.until("removal reported") { events.since(before).contains(where: isRemoval) }
        let after = events.since(before)
        let removed = after.compactMap { event -> TransferID? in
            if case .transferRemoved(let id) = event { id } else { nil }
        }
        #expect(Set(removed) == [received, sent])
        let removal = try #require(after.firstIndex(where: isRemoval))
        let lastTransfer = try #require(after.lastIndex { if case .transferRemoved = $0 { true } else { false } })
        #expect(lastTransfer < removal)
        try await Task.sleep(for: .seconds(3))
        #expect(!events.since(before + removal).contains { event in
            if case .peer(let p) = event { p.id == a.connectID } else { false }
        }, "a forgotten device was reported again")

        // Back on the network: a new record, with nothing of the old one.
        await a.start()
        try await b.connect(toAddress: "127.0.0.1:\(aPort + 1)")
        try await Self.until("online again") { await Self.state(b, of: a.connectID) == .online }
        #expect(await !b.transfers().contains { $0.id.peer == a.connectID })
        #expect(await !b.textNotes().contains { $0.peer == a.connectID })
        try await b.sendText("back", to: a.connectID)

        await a.stop()
        await b.stop()
    }

    @Test func forgetRefusesAnOnlineOrBusyDevice() async throws {
        let (a, _, _) = try Self.makeSession("Victor6")
        let (b, _, bPort) = try Self.makeSession("Whiskey6")
        try await Self.connectPair(a, b, bPort: bPort)
        #expect(await !b.forget(a.connectID))
        #expect(await Self.state(b, of: a.connectID) == .online)
        try await b.sendText("still here", to: a.connectID)

        await a.stop()
        await b.reconnect(a.connectID)
        try await Self.until("unreachable") {
            if case .unreachable? = await Self.state(b, of: a.connectID) { true } else { false }
        }
        let src = try Scratch()
        try src.write("x.txt", Data("x".utf8))
        let busy = TransferID(peer: a.connectID, key: 77)
        try await b.stageOutgoing([src.url("x.txt")], key: busy.key, to: a.connectID)
        await b.forceTransferStateForTest(busy, .transferring)
        #expect(await !b.forget(a.connectID))
        #expect(await b.peers().contains { $0.id == a.connectID })
        #expect(await b.transfers().contains { $0.id == busy })

        // Once nothing with it is busy, it can go.
        await b.forceTransferStateForTest(busy, .failed("gone"))
        #expect(await b.forget(a.connectID))
        #expect(await !b.transfers().contains { $0.id == busy })
        await b.stop()
    }

    /// The app waits for `.peerRemoved` before it clears what it shows of a forgotten device.
    @Test func forgettingAnUnknownDeviceStillReportsIt() async throws {
        let events = EventLog()
        let (a, _, _) = try Self.makeSession("Xray6", onEvent: events.record)
        let nobody = ConnectID(rawValue: "NOBODY")
        #expect(await a.forget(nobody))
        try await Self.until("removal reported") {
            events.since(0).contains { if case .peerRemoved(let id) = $0 { id == nobody } else { false } }
        }
    }

    /// Only a device the user added by address is user-added; one that registered itself with
    /// us is manual too, but not that.
    @Test func userAddedReachesTheSnapshot() async throws {
        let (a, _, _) = try Self.makeSession("Yankee6")
        let (b, _, bPort) = try Self.makeSession("Zulu6")
        try await Self.connectPair(a, b, bPort: bPort)
        let atA = try #require(await a.peers().first { $0.id == b.connectID })
        #expect(atA.isManual && atA.isUserAdded)
        let atB = try #require(await b.peers().first { $0.id == a.connectID })
        #expect(atB.isManual && !atB.isUserAdded)
        await a.stop()
        await b.stop()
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
