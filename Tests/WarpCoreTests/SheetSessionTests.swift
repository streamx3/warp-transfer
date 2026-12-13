// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Synchronization
import Testing
import WarpWire
@testable import WarpCore

/// What the iOS share sheet's own session needs from the core to send files (vault 18.10, step 2,
/// C1-C8): a short-lived, send-only session under its app's ConnectID and ports, which no pull
/// may reach once the sheet has given up, which takes nothing in, never restarts, and can be cut
/// from an expiry handler. The tests that count event loop threads or use `DirectNote` live in
/// `DirectNoteTests` (below), whose thread counts must not run beside them.
@Suite(.serialized) struct SheetSessionTests {
    typealias Loopback = LoopbackTests

    /// A session set up as the share sheet's: discovery off, an ephemeral store holding the app's
    /// ConnectID, the app's ports bound on every address (`bindAddress` nil, as the app's), and,
    /// unless told otherwise, taking nothing in and never restarting.
    static func makeSheetStyle(_ name: String, id: ConnectID, port: UInt16, bindAddress: String? = nil,
                               acceptsIncoming: Bool = false, restartsOnNetworkChange: Bool = false,
                               onEvent: (@Sendable (WarpEvent) -> Void)? = nil) throws -> (WarpSession, URL) {
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("warptransfer-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let config = WarpConfiguration(groupCode: "LoopbackGroup", displayName: "Test \(name)", userName: name.lowercased(),
                                       hostname: name.lowercased(), port: port, authPort: port + 1,
                                       downloadDirectory: downloads, autoAccept: false, useDiscovery: false,
                                       addressOverride: [IPAddress("127.0.0.1")!], bindAddress: bindAddress,
                                       acceptsIncoming: acceptsIncoming, restartsOnNetworkChange: restartsOnNetworkChange)
        let session = WarpSession(configuration: config, store: EphemeralStateStore(id: id))
        Task {
            for await e in session.events { onEvent?(e) }
        }
        return (session, downloads)
    }

    static func transfer(_ s: WarpSession, _ id: TransferID) async -> TransferSnapshot? {
        await s.transfers().first { $0.id == id }
    }

    static func isFailed(_ state: TransferState?) -> Bool {
        if case .failed = state { true } else { false }
    }

    static func entries(_ folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// For a `defer`: stops `sessions`, then removes `folders`, however the test ends. A `defer`
    /// cannot wait, so this runs in a task of its own; a session the test stopped already is
    /// stopped again, which does nothing. Otherwise a test that ends early leaves servers running
    /// for the rest of the run, and every run leaves its folders behind.
    static func cleanUp(_ sessions: [WarpSession], _ folders: [URL]) {
        Task {
            for s in sessions { await s.stop() }
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
        }
    }

    // MARK: C1, test 1

    /// A pull the caller refuses: StartTransfer is answered "offer withdrawn" before anything is
    /// read, the record is `.cancelledBySender`, and the receiver keeps nothing. A retry asks again,
    /// and a pull let through runs as any other.
    @Test func mayStartDecidesEachPull() async throws {
        let (a, aDownloads, _) = try Loopback.makeSession("Papa")
        let (b, bDownloads, bPort) = try Loopback.makeSession("Quebec", autoAccept: true)
        let src = try Scratch()
        defer { Self.cleanUp([a, b], [aDownloads, bDownloads, src.root]) }
        try await Loopback.connectPair(a, b, bPort: bPort)
        var payload = Data(count: 300_000)
        payload.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try src.write("photo.bin", payload)

        let asked = DirectNoteTests.Counter()
        let allow = Mutex(false)
        let id = try await a.send([src.url("photo.bin")], to: b.connectID, options: SendOptions(),
                                  mayStart: { asked.add(); return allow.withLock { $0 } })
        let bid = TransferID(peer: a.connectID, key: id.key)
        try await Loopback.until("refused at A") { await Self.transfer(a, id)?.state == .cancelledBySender }
        try await Loopback.until("failed at B") { Self.isFailed(await Self.transfer(b, bid)?.state) }
        guard case .failed(let why) = await Self.transfer(b, bid)?.state else { return }
        #expect(why.contains(WarpSession.offerWithdrawn))
        #expect(asked.value == 1)
        let refused = try #require(await Self.transfer(a, id))
        #expect(refused.bytesTransferred == 0)
        #expect(!refused.allWritten)
        #expect(!refused.deliveryConfirmed)
        #expect(await Self.transfer(b, bid)?.bytesTransferred == 0)
        #expect(Self.entries(bDownloads).isEmpty)
        // Ended already: cancel leaves it as it is and says so.
        #expect(await a.cancel(id, rpcTimeout: .seconds(2)) == .cancelledBySender)

        allow.withLock { $0 = true }
        try await a.retry(id)
        try await Loopback.until("finished on both sides") {
            let x = await Self.transfer(a, id)?.state
            let y = await Self.transfer(b, bid)?.state
            return x == .finished && y == .finished
        }
        #expect(asked.value == 2)
        let sent = try #require(await Self.transfer(a, id))
        #expect(sent.allWritten)
        // B is gRPC Swift: finished at trailers and TCP acknowledgement, an exact rule.
        #expect(sent.deliveryConfirmed)
        #expect(try Data(contentsOf: bDownloads.appendingPathComponent("photo.bin")) == payload)

        await a.stop()
        await b.stop()
    }

    /// The sheet's gate in miniature (OutboxKit's `FileSendGate`): the pull and the withdrawal
    /// decide under one lock, and the first one wins.
    final class PullGate: Sendable {
        private enum Stage { case offered, pulling, withdrawn }
        private let stage = Mutex(Stage.offered)

        func startPull() -> Bool {
            stage.withLock { stage in
                guard stage == .offered else { return false }
                stage = .pulling
                return true
            }
        }

        func withdraw() -> Bool {
            stage.withLock { stage in
                guard stage == .offered else { return false }
                stage = .withdrawn
                return true
            }
        }
    }

    // MARK: C1, test 2

    /// A receiver that accepts at once, against a withdrawal 0-50 ms after the offer, 200 times:
    /// whenever the gate says no pull started, the receiver has no file, whichever came first.
    ///
    /// Every other withdrawn round leaves its offer standing until the receiver's pull has met the
    /// gate, as when the sheet expires and aborts without a cancel: then only `mayStart` stands
    /// between that pull and the file. A cancel made at once ends the record first, and the pull
    /// is refused before `mayStart` is asked, so those rounds alone never test it.
    @Test func aWithdrawnOfferIsNeverPulled() async throws {
        let (a, aDownloads, _) = try Loopback.makeSession("Romeo")
        let (b, bDownloads, bPort) = try Loopback.makeSession("Sierra", autoAccept: true)
        let src = try Scratch()
        defer { Self.cleanUp([a, b], [aDownloads, bDownloads, src.root]) }
        try await Loopback.connectPair(a, b, bPort: bPort)
        let rounds = 200
        for i in 0..<rounds { try src.write("r\(i).txt", Data("round \(i)".utf8)) }

        var withdrawn: [Int] = [], pulled: [Int] = []
        let refusals = DirectNoteTests.Counter()
        for i in 0..<rounds {
            let gate = PullGate()
            // Reserved first and written down before the offer, as the sheet does.
            let key = await a.reserveOfferKey()
            let id = TransferID(peer: b.connectID, key: key)
            let item = src.url("r\(i).txt")
            let sending = Task {
                try await a.send([item], to: b.connectID, options: SendOptions(reuseKey: key), mayStart: {
                    let go = gate.startPull()
                    if !go { refusals.add() }
                    return go
                })
            }
            try await Task.sleep(for: .microseconds(Int.random(in: 0...50_000)))
            if gate.withdraw() {
                withdrawn.append(i)
                #expect(try await sending.value == id)
                if withdrawn.count.isMultiple(of: 2) {
                    // The offer has been taken, and the receiver pulls at once: wait until its
                    // pull has been answered, up to half a second.
                    let bid = TransferID(peer: a.connectID, key: key)
                    var polls = 0
                    while await Self.transfer(b, bid)?.state.isActive != false, polls < 100 {
                        try await Task.sleep(for: .milliseconds(5))
                        polls += 1
                    }
                }
                let state = await a.cancel(id, rpcTimeout: .seconds(2))
                #expect(state == .cancelledBySender)
            } else {
                pulled.append(i)
                #expect(try await sending.value == id)
                // Polled finely: the rounds add up.
                var polls = 0
                while await Self.transfer(a, id)?.state.isActive != false, polls < 2000 {
                    try await Task.sleep(for: .milliseconds(5))
                    polls += 1
                }
                #expect(await Self.transfer(a, id)?.state == .finished)
            }
        }
        try await Loopback.until("every receive ended") {
            await b.transfers().allSatisfy { !$0.state.isActive }
        }
        let received = await b.transfers()
        func state(_ i: Int) -> TransferState? {
            received.first { $0.topLevelNames == ["r\(i).txt"] }?.state
        }
        for i in withdrawn {
            #expect(state(i) != .finished, "round \(i): withdrawn, but the receiver finished it")
            #expect(!FileManager.default.fileExists(atPath: bDownloads.appendingPathComponent("r\(i).txt").path),
                    "round \(i): withdrawn, but the receiver has the file")
        }
        // Records of rounds long over may have been forgotten to make room; the files stay.
        for i in pulled {
            #expect(FileManager.default.fileExists(atPath: bDownloads.appendingPathComponent("r\(i).txt").path),
                    "round \(i): pulled, but \(String(describing: state(i)))")
        }
        // Both ways must have happened, or the race was never run; and `mayStart` must have
        // refused some pulls, or it was never what kept a withdrawn offer from being pulled.
        #expect(!withdrawn.isEmpty)
        #expect(!pulled.isEmpty)
        #expect(refusals.value > 0, "mayStart never refused a pull")

        await a.stop()
        await b.stop()
    }

    // MARK: Decision 10

    /// How the offer under the old key ended.
    enum OldKey: String, CaseIterable, Sendable {
        /// Withdrawn by a cancel (CancelTransferOpRequest).
        case cancelled
        /// Failed by a suspend, in a session that has resumed since.
        case suspendedAndResumed
        /// Cancelled, then forgotten.
        case forgotten
    }

    /// The iOS app withdraws its offers still waiting for Accept when it leaves the network, and
    /// offers them again under new keys (vault 18.10, decision 10). It relies on this: a pull of
    /// the old key, after a cancel, after a suspend and a resume in the same process, or once the
    /// record is forgotten, is answered "no such pending transfer" before anything is read, and
    /// leaves the record as it ended. Only a `retry` or a `send` reusing the key would offer it
    /// again, and the app does neither with a withdrawn key.
    @Test(arguments: OldKey.allCases)
    func aWithdrawnOrSuspendedOfferIsNeverPulledUnderItsKey(_ how: OldKey) async throws {
        let receipt = HeldTrailersTests.Receipt()
        receipt.gate.open()
        try await HeldTrailersTests.withOffer { f in
            defer { receipt.openAll() }
            let a = f.a
            switch how {
            case .cancelled:
                #expect(await a.cancel(f.id, rpcTimeout: .seconds(2)) == .cancelledBySender)
            case .suspendedAndResumed:
                await a.suspend()
                await a.resume()
                try await Loopback.until("running again") {
                    if case .running = await a.status { true } else { false }
                }
                #expect(await Self.transfer(a, f.id)?.state == .failed("Stopped"))
            case .forgotten:
                #expect(await a.cancel(f.id, rpcTimeout: .seconds(2)) == .cancelledBySender)
                await a.remove(f.id)
                #expect(await Self.transfer(a, f.id) == nil)
            }
            let ended = await Self.transfer(a, f.id)?.state

            // The receiver accepts the old row now, in B's name.
            receipt.hangUp.open()
            await HeldTrailersTests.receive(f, userAgent: HeldTrailersTests.upstream, into: receipt)
            let outcome = receipt.outcome ?? "none"
            #expect(outcome.hasPrefix("error") && outcome.contains("no such pending transfer"), "\(outcome)")
            #expect(receipt.read == 0)
            let after = await Self.transfer(a, f.id)
            #expect(after?.state == ended)
            #expect((after?.bytesTransferred ?? 0) == 0)
        }
    }

    // MARK: C2, test 3

    /// A session that takes nothing refuses offers and notes before anything else, and keeps
    /// nothing; the sender learns at once.
    @Test func aSessionThatTakesNothingRefusesOffersAndNotes() async throws {
        let port = Loopback.takePortPair()
        let (s, sDownloads) = try Self.makeSheetStyle("Tango", id: ConnectID.generate(hostname: "tango"), port: port,
                                                      bindAddress: "127.0.0.1")
        let (r, rDownloads, _) = try Loopback.makeSession("Uniform")
        let src = try Scratch()
        defer { Self.cleanUp([r, s], [sDownloads, rDownloads, src.root]) }
        try await Loopback.connectPair(r, s, bPort: port)
        try src.write("x.txt", Data("x".utf8))

        await #expect(throws: WarpError.self) { try await r.send([src.url("x.txt")], to: s.connectID) }
        guard case .failed(let why) = try #require(await r.transfers().first).state else {
            Issue.record("the offer did not fail")
            return
        }
        #expect(why.contains(WarpSession.notReceiving))
        await #expect(throws: WarpError.self) { try await r.sendText("hello", to: s.connectID) }
        // Not even a hostile peer's offer, under any key, gets a record.
        await #expect(throws: (any Error).self) {
            try await r.sendRawOffer(names: ["y.txt"], key: 42, to: s.connectID)
        }
        #expect(await s.transfers().isEmpty)
        #expect(await s.textNotes().isEmpty)
        #expect(Self.entries(sDownloads).isEmpty)

        await r.stop()
        await s.stop()
    }

    // MARK: C5, C8, test 5

    /// The sheet's whole run against our own receiver: bind the app's ports on every address,
    /// register directly, offer under a reserved key, finished with `deliveryConfirmed`, stop;
    /// then the app's own session, under the same ConnectID, binds the ports at once.
    @Test func aSheetStyleSessionSendsAndHandsThePortsBack() async throws {
        let appID = ConnectID.generate(hostname: "phone")
        let port = Loopback.takePortPair()
        let (s, sDownloads) = try Self.makeSheetStyle("Victor", id: appID, port: port)
        let (r, rDownloads, rPort) = try Loopback.makeSession("Whiskey", autoAccept: true)
        let src = try Scratch()
        defer { Self.cleanUp([s, r], [sDownloads, rDownloads, src.root]) }
        var payload = Data(count: 3_000_000)
        payload.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try src.write("video.mov", payload)

        await r.start()
        await s.start()
        guard case .running = await s.status else { Issue.record("the sheet did not bind"); return }
        #expect(s.connectID == appID)
        try await s.connect(toAddress: "127.0.0.1:\(rPort + 1)")
        try await Loopback.until("online") { await Loopback.state(s, of: r.connectID) == .online }

        let key = await s.reserveOfferKey()
        let id = try await s.send([src.url("video.mov")], to: r.connectID, options: SendOptions(reuseKey: key),
                                  mayStart: { true })
        #expect(id.key == key)
        try await Loopback.until("sent") { await Self.transfer(s, id)?.state.isActive == false }
        let sent = try #require(await Self.transfer(s, id))
        #expect(sent.state == .finished)
        #expect(sent.allWritten)
        #expect(sent.deliveryConfirmed)
        await s.stop()

        let rid = TransferID(peer: appID, key: key)
        try await Loopback.until("received") { await Self.transfer(r, rid)?.state == .finished }
        #expect(try Data(contentsOf: rDownloads.appendingPathComponent("video.mov")) == payload)

        let (app, appDownloads) = try Self.makeSheetStyle("Xray", id: appID, port: port, acceptsIncoming: true,
                                                          restartsOnNetworkChange: true)
        defer { Self.cleanUp([app], [appDownloads]) }
        await app.start()
        guard case .running = await app.status else {
            Issue.record("the app could not bind after the sheet: \(await app.status)")
            return
        }
        #expect(app.connectID == appID)
        await app.stop()
        await r.stop()
    }

    // MARK: Test 6, the lock

    /// The ports are the lock between the app and its sheet: a second session binding the same
    /// two ports on every address fails to start, and dials and registers nothing. The receiver
    /// hears nothing from it, and the first session is untouched.
    @Test func aSecondSessionOnTheSamePortsFailsAndDialsNothing() async throws {
        let appID = ConnectID.generate(hostname: "phone")
        let port = Loopback.takePortPair()
        let (app, appDownloads) = try Self.makeSheetStyle("Yankee", id: appID, port: port, acceptsIncoming: true,
                                                          restartsOnNetworkChange: true)
        let (sheet, sheetDownloads) = try Self.makeSheetStyle("Zulu", id: appID, port: port)
        let (r, rDownloads, rPort) = try Loopback.makeSession("Alfa")
        defer { Self.cleanUp([sheet, app, r], [appDownloads, sheetDownloads, rDownloads]) }
        await r.start()
        await app.start()
        guard case .running = await app.status else { Issue.record("the app did not bind"); return }

        await sheet.start()
        guard case .failed = await sheet.status else {
            Issue.record("a second session bound the same ports: \(await sheet.status)")
            await sheet.stop()
            return
        }
        await #expect(throws: WarpError.notRunning) { try await sheet.connect(toAddress: "127.0.0.1:\(rPort + 1)") }
        try await Task.sleep(for: .seconds(1))
        #expect(await r.acceptedConnectionsForTest == 0)
        #expect(await r.peers().isEmpty)

        // The app still holds both ports, and is the one that answers on them.
        try await app.connect(toAddress: "127.0.0.1:\(rPort + 1)")
        try await Loopback.until("app online") {
            let x = await Loopback.state(app, of: r.connectID)
            let y = await Loopback.state(r, of: appID)
            return x == .online && y == .online
        }
        await sheet.stop()
        await app.stop()
        await r.stop()
    }

    /// What a second bind of the same two ports actually does here (BSD sockets, SO_REUSEADDR as
    /// the transport sets, no SO_REUSEPORT): it fails when both sessions bind the same address,
    /// every address or one alike, but a session bound to one address and another bound to every
    /// address coexist, in either order. The lock holds only while both bind every address, which
    /// is why neither the app nor the sheet may set `bindAddress`.
    @Test(arguments: [(String?.none, String?.none, false), ("127.0.0.1", "127.0.0.1", false),
                      (nil, "127.0.0.1", true), ("127.0.0.1", nil, true)])
    func whichSecondBindsFail(first: String?, second: String?, bothBind: Bool) async throws {
        let id = ConnectID.generate(hostname: "phone")
        let port = Loopback.takePortPair()
        let (one, oneDownloads) = try Self.makeSheetStyle("Bravo", id: id, port: port, bindAddress: first)
        let (two, twoDownloads) = try Self.makeSheetStyle("Charlie", id: id, port: port, bindAddress: second)
        defer { Self.cleanUp([two, one], [oneDownloads, twoDownloads]) }
        await one.start()
        guard case .running = await one.status else { Issue.record("the first did not bind"); return }
        await two.start()
        let status = await two.status
        let secondBound = if case .running = status { true } else { false }
        #expect(secondBound == bothBind, "\(first ?? "*") then \(second ?? "*"): \(status)")
        await two.stop()
        await one.stop()
    }

    // MARK: C6, test 7

    /// `cancel` returns the state the transfer ended in, within its `rpcTimeout`, against a peer
    /// whose port takes the connection and never answers; an ended one, at once, with no call.
    @Test func cancelIsBoundedByItsRPCTimeout() async throws {
        let (a, aDownloads, _) = try Loopback.makeSession("Delta")
        defer { Self.cleanUp([a], [aDownloads]) }
        await a.start()
        let (fd, silentPort) = try DirectNoteTests.silentListener()
        defer { close(fd) }
        let ip = try #require(IPAddress("127.0.0.1"))
        let identity = try LocalIdentity.generate(hostname: "silent", addresses: [ip])
        let link = try PeerLink(address: ip, port: silentPort, certificatePEM: identity.certificatePEM)
        let silent = ConnectID(rawValue: "SILENT-00000000000000000001")
        _ = await a.addPeerForTest(silent, link: link, state: .online)
        let src = try Scratch()
        defer { try? FileManager.default.removeItem(at: src.root) }
        try src.write("x.txt", Data("x".utf8))

        let waiting = TransferID(peer: silent, key: 1)
        try await a.stageOutgoing([src.url("x.txt")], key: waiting.key, to: silent)
        var started = ContinuousClock.now
        #expect(await a.cancel(waiting, rpcTimeout: .milliseconds(500)) == .cancelledBySender)
        var elapsed = ContinuousClock.now - started
        // The bounds tell `rpcTimeout` from the 10 s default with room for a stalled pool.
        #expect(elapsed >= .milliseconds(400), "the call was not made: \(elapsed)")
        #expect(elapsed < .seconds(5), "\(elapsed)")

        let running = TransferID(peer: silent, key: 2)
        try await a.stageOutgoing([src.url("x.txt")], key: running.key, to: silent)
        await a.forceTransferStateForTest(running, .transferring)
        started = ContinuousClock.now
        #expect(await a.cancel(running, rpcTimeout: .milliseconds(500)) == .stoppedBySender)
        elapsed = ContinuousClock.now - started
        #expect(elapsed < .seconds(5), "\(elapsed)")

        let done = TransferID(peer: silent, key: 3)
        try await a.stageOutgoing([src.url("x.txt")], key: done.key, to: silent)
        await a.forceTransferStateForTest(done, .finished)
        started = ContinuousClock.now
        // A call would cost the whole 5 s.
        #expect(await a.cancel(done, rpcTimeout: .seconds(5)) == .finished)
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(await Self.transfer(a, done)?.state == .finished)

        #expect(await a.cancel(TransferID(peer: silent, key: 99)) == nil)
        await a.stop()
    }

    // MARK: C3, test 9

    /// With `restartsOnNetworkChange` off an address change is reported, once per change, and the
    /// session keeps its certificate and its ports. With it on (the default) it restarts.
    @Test func anAddressChangeIsReportedInsteadOfRestarting() async throws {
        let port = Loopback.takePortPair()
        let stopped = DirectNoteTests.Counter()
        let (s, sDownloads) = try Self.makeSheetStyle("Echo", id: ConnectID.generate(hostname: "echo"), port: port,
                                                      bindAddress: "127.0.0.1", onEvent: { event in
                                                          if case .status(.stopped) = event { stopped.add() }
                                                      })
        defer { Self.cleanUp([s], [sDownloads]) }
        let reported = Mutex<[[String]]>([])
        let reader = Task { for await change in s.addressChanges { reported.withLock { $0.append(change) } } }
        defer { reader.cancel() }
        await s.start()
        let certificate = await s.certificateForTest
        let loopback = try #require(IPAddress("127.0.0.1")), other = try #require(IPAddress("10.9.8.7"))

        await s.setCurrentAddresses { [loopback] }
        await s.restartIfAddressesChanged()
        await s.setCurrentAddresses { [loopback, other] }
        await s.restartIfAddressesChanged()
        await s.restartIfAddressesChanged()
        await s.setCurrentAddresses { [loopback] }
        await s.restartIfAddressesChanged()
        try await Loopback.until("reported") { reported.withLock { $0.count } >= 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(reported.withLock { $0 } == [["10.9.8.7", "127.0.0.1"], ["127.0.0.1"]])
        guard case .running = await s.status else { Issue.record("not running: \(await s.status)"); return }
        #expect(await s.certificateForTest == certificate)
        #expect(stopped.value == 0)
        await s.stop()

        // The default restarts with a new certificate, and reports nothing.
        let restarts = DirectNoteTests.Counter()
        let (d, dDownloads, _) = try Loopback.makeSession("Foxtrot", onEvent: { event in
            if case .status(.stopped) = event { restarts.add() }
        })
        defer { Self.cleanUp([d], [dDownloads]) }
        let quiet = Mutex(0)
        let quietReader = Task { for await _ in d.addressChanges { quiet.withLock { $0 += 1 } } }
        defer { quietReader.cancel() }
        await d.start()
        let before = await d.certificateForTest
        await d.setCurrentAddresses { [loopback, other] }
        await d.restartIfAddressesChanged()
        guard case .running = await d.status else { Issue.record("did not restart: \(await d.status)"); return }
        #expect(await d.certificateForTest != before)
        try await Loopback.until("restarted") { restarts.value == 1 }
        #expect(quiet.withLock { $0 } == 0)
        await d.stop()
    }

    // MARK: C8, test 11

    /// A send to a receiver whose flow control says nothing about its app (grpc-java here) is
    /// finished only by the best-effort settle: `.finished`, every piece written, not confirmed.
    /// One to grpc-core 1.48+ (upstream) is confirmed. Both say nothing while delivering.
    @Test(arguments: [(HeldTrailersTests.upstream, true), ("grpc-java-okhttp/1.68.1", false)])
    func onlyAnExactRuleConfirmsADelivery(userAgent: String, confirmed: Bool) async throws {
        let receipt = HeldTrailersTests.Receipt()
        receipt.gate.open()
        try await HeldTrailersTests.withOffer { f in
            defer { receipt.openAll() }
            let call = Task {
                await HeldTrailersTests.receive(f, userAgent: userAgent, credits: confirmed ? .asRead : .none,
                                                into: receipt)
            }
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            let sent = try #require(await Self.transfer(f.a, f.id))
            #expect(sent.state == .finished)
            #expect(sent.allWritten)
            #expect(sent.deliveryConfirmed == confirmed)
            receipt.hangUp.open()
            await call.value
            #expect(receipt.outcome == "ok")
        }
    }

    /// While a held send waits for its receiver's app, every piece is written and nothing is
    /// confirmed yet.
    @Test func allWrittenComesBeforeTheConfirmation() async throws {
        let receipt = HeldTrailersTests.Receipt()
        try await HeldTrailersTests.withOffer { f in
            defer { receipt.openAll() }
            let call = Task { await HeldTrailersTests.receive(f, userAgent: HeldTrailersTests.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            let delivering = try #require(await Self.transfer(f.a, f.id))
            #expect(delivering.state == .transferring)
            #expect(delivering.allWritten)
            #expect(!delivering.deliveryConfirmed)
            receipt.gate.open()
            try await SendDrainTests.untilEnded("sender done", f.a, f.id)
            #expect(await Self.transfer(f.a, f.id)?.deliveryConfirmed == true)
            receipt.hangUp.open()
            await call.value
        }
    }

    // MARK: C7, test 8

    /// An abort while a send's trailers are held for a grpc-core receiver's app ends that delivery
    /// with its connection: the send fails as aborted at once, not at its stall limit (600 s here),
    /// and the receiver's call ends without its trailers, so it keeps nothing.
    @Test func abortNowEndsAHeldDelivery() async throws {
        let receipt = HeldTrailersTests.Receipt()
        try await HeldTrailersTests.withOffer { f in
            defer { receipt.openAll() }
            let call = Task { await HeldTrailersTests.receive(f, userAgent: HeldTrailersTests.upstream, into: receipt) }
            try await SendDrainTests.untilDelivering(f.a, f.id)
            try await Loopback.until("pinging for credit") { await f.a.pingsSent > 0 }
            let a = f.a
            let took = await DirectNoteTests.timed { a.abortNow() }
            #expect(took < .milliseconds(550), "abortNow took \(took)")
            try await Loopback.until("the send ended", timeout: 3) {
                await Self.transfer(a, f.id)?.state.isActive == false
            }
            let sent = try #require(await Self.transfer(a, f.id))
            #expect(sent.state == .failed(WarpSession.aborted))
            // Every piece had been handed to gRPC: "it may have arrived", as far as this side knows.
            #expect(sent.allWritten)
            #expect(!sent.deliveryConfirmed)
            receipt.openAll()
            await call.value
            #expect(receipt.outcome?.hasPrefix("error") == true, "\(String(describing: receipt.outcome))")
        }
    }

    /// A send stopped partway through, by either side, was not all written, though the run that
    /// wrote it ends without an error at the stop (`PieceSource.run`): `allWritten` stays false,
    /// and the sheet says "Not sent completely", not "it may have arrived".
    @Test(arguments: [true, false])
    func aSendStoppedPartwayIsNotAllWritten(bySender: Bool) async throws {
        let (a, aDownloads, _) = try Loopback.makeSession(bySender ? "Romeo2" : "Sierra2", compression: false)
        let (b, bDownloads, bPort) = try Loopback.makeSession(bySender ? "Tango2" : "Uniform2", autoAccept: true,
                                                              compression: false)
        let src = try Scratch()
        defer { Self.cleanUp([a, b], [aDownloads, bDownloads, src.root]) }
        try await Loopback.connectPair(a, b, bPort: bPort)
        let size = 4 << 20
        try src.write("big.bin", Data(count: size))
        // The sender's handler waits after its first piece until the stop has been made.
        let held = Gate()
        await a.setAfterPiece { await held.wait() }
        let id = try await a.send([src.url("big.bin")], to: b.connectID)
        let bid = TransferID(peer: a.connectID, key: id.key)
        try await Loopback.until("the first piece written") { held.reached >= 1 }
        if bySender {
            #expect(await a.cancel(id, rpcTimeout: .seconds(2)) == .stoppedBySender)
        } else {
            #expect(await b.cancel(bid, rpcTimeout: .seconds(2)) == .stoppedByReceiver)
            try await Loopback.until("stopped at A") { await Self.transfer(a, id)?.state == .stoppedByReceiver }
        }
        held.open()
        // The handler stops before its next piece and says what it wrote (`sendEnded`).
        try await Loopback.until("the handler ended") { (await Self.transfer(a, id)?.bytesTransferred ?? 0) > 0 }
        let stopped = try #require(await Self.transfer(a, id))
        #expect(stopped.state == (bySender ? .stoppedBySender : .stoppedByReceiver))
        #expect(stopped.bytesTransferred < UInt64(size))
        #expect(!stopped.allWritten)
        #expect(!stopped.deliveryConfirmed)
        await a.stop()
        await b.stop()
    }

    /// A send cancelled while its files are still being read is never offered: `cancel` returns
    /// its final state, `send` returns without offering, and the receiver hears of nothing. Before,
    /// the offer went out once the files were read, and an auto-accepting receiver pulled it all.
    @Test func aSendCancelledWhileCalculatingIsNeverOffered() async throws {
        let (a, aDownloads, _) = try Loopback.makeSession("Victor2")
        let (b, bDownloads, bPort) = try Loopback.makeSession("Whiskey2", autoAccept: true)
        let src = try Scratch()
        defer { Self.cleanUp([a, b], [aDownloads, bDownloads, src.root]) }
        try await Loopback.connectPair(a, b, bPort: bPort)
        try src.write("x.txt", Data("x".utf8))
        // Holds the send once its files are read, as a folder of many files does while it is read.
        let reading = Gate()
        await a.setAfterPlan { await reading.wait() }
        let key = await a.reserveOfferKey()
        let id = TransferID(peer: b.connectID, key: key)
        let sending = Task {
            try await a.send([src.url("x.txt")], to: b.connectID, options: SendOptions(reuseKey: key))
        }
        try await Loopback.until("reading the files") { reading.reached >= 1 }
        #expect(await Self.transfer(a, id)?.state == .calculating)
        #expect(await a.cancel(id, rpcTimeout: .seconds(2)) == .cancelledBySender)
        reading.open()
        #expect(try await sending.value == id)
        // An offer would have been taken by now: `send` returns only once it has been.
        #expect(await Self.transfer(a, id)?.state == .cancelledBySender)
        #expect(await !a.hasActiveTransfers())
        #expect(await b.transfers().isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await b.transfers().isEmpty)
        #expect(Self.entries(bDownloads).isEmpty)
        await a.stop()
        await b.stop()
    }

    /// A withdrawal that overtakes its offer, as one can on upstream (each call on a thread of its
    /// own, and the offer listed only after its checks and its notification), is said again once
    /// the offer has been taken: the receiver's row ends withdrawn rather than waiting for an
    /// Accept that nothing will honour.
    @Test func aWithdrawalThatOvertakesItsOfferIsSaidAgain() async throws {
        let (a, aDownloads, _) = try Loopback.makeSession("Xray2")
        let (b, bDownloads, bPort) = try Loopback.makeSession("Yankee2")
        let src = try Scratch()
        defer { Self.cleanUp([a, b], [aDownloads, bDownloads, src.root]) }
        try await Loopback.connectPair(a, b, bPort: bPort)
        try src.write("x.txt", Data("x".utf8))
        let arriving = Gate()
        await b.setBeforeOffer { await arriving.wait() }
        let key = await a.reserveOfferKey()
        let id = TransferID(peer: b.connectID, key: key)
        let bid = TransferID(peer: a.connectID, key: key)
        let sending = Task {
            try await a.send([src.url("x.txt")], to: b.connectID, options: SendOptions(reuseKey: key))
        }
        try await Loopback.until("the offer on its way") { arriving.reached >= 1 }
        // B hears of the withdrawal first, with nothing to withdraw yet.
        #expect(await a.cancel(id, rpcTimeout: .seconds(2)) == .cancelledBySender)
        #expect(await Self.transfer(b, bid) == nil)
        arriving.open()
        #expect(try await sending.value == id)
        #expect(await Self.transfer(b, bid)?.state == .cancelledBySender)
        #expect(await Self.transfer(a, id)?.state == .cancelledBySender)
        await a.stop()
        await b.stop()
    }
}

extension WarpSession {
    /// Connections both servers accepted since they started.
    var acceptedConnectionsForTest: Int {
        servers.compactMap { ($0 as? RunningServer)?.connections?.acceptedCount }.reduce(0, +)
    }

    /// Connections the TLS server accepted since it started.
    var acceptedTLSConnectionsForTest: Int { warpConnections?.acceptedCount ?? 0 }

    /// The TLS server's listening socket.
    var warpListenerForTest: (any Channel)? { warpConnections?.listenerForTest }

    func setAfterPlan(_ hook: @escaping @Sendable () async -> Void) { afterPlan = hook }

    func setBeforeOffer(_ hook: @escaping @Sendable () async -> Void) { beforeOffer = hook }

    func setCurrentAddresses(_ addresses: @escaping @Sendable () -> [IPAddress]) { currentAddresses = addresses }

    func forceTransferStateForTest(_ id: TransferID, _ state: TransferState) {
        transferTable[id]?.snapshot.state = state
    }
}

/// The step-2 tests that make or count event loop threads, in `DirectNoteTests`' serialized run:
/// `DirectNote` makes a thread of its own for each call, and the thread counts there and here
/// must not see each other's.
extension DirectNoteTests {
    typealias Sheet = SheetSessionTests

    // MARK: C2, test 3

    /// A note from the sheet of another device to a session that takes nothing is refused, and
    /// counts as refused: nothing was kept, so it may go again.
    @Test func aSessionThatTakesNothingRefusesDirectNotes() async throws {
        let port = Loopback.takePortPair()
        let (s, sDownloads) = try Sheet.makeSheetStyle("Golf3", id: ConnectID.generate(hostname: "golf3"), port: port,
                                                       bindAddress: "127.0.0.1")
        let (r, rDownloads, _) = try Loopback.makeSession("Hotel3")
        defer { Sheet.cleanUp([r, s], [sDownloads, rDownloads]) }
        try await Loopback.connectPair(r, s, bPort: port)
        let error = await Self.send("from another sheet", as: r.connectID, to: Self.target(port, hostname: "golf3"))
        guard case .refused(.other(let why)) = error else {
            Issue.record("expected a refusal, got \(String(describing: error))")
            return
        }
        #expect(why.contains(WarpSession.notReceiving))
        #expect(error?.mayHaveArrived == false)
        #expect(await s.textNotes().isEmpty)
        await r.stop()
        await s.stop()
    }

    // MARK: C4, test 4

    /// `check` takes `send`'s steps up to the call: the certificate, opened with the group code,
    /// naming the host. Nothing reaches the receiver but the certificate request (no TLS
    /// connection), it settles at its 2 s cap however long a timeout it is given, and its thread
    /// is gone afterwards.
    @Test func checkProbesWithoutSending() async throws {
        let (a, aDownloads, aPort) = try Loopback.makeSession("India3")
        defer { Sheet.cleanUp([a], [aDownloads]) }
        await a.start()
        let before = Self.directThreads()
        let id = ConnectID(rawValue: "SHEET-1")
        func check(_ target: DirectNote.Target, code: String = "LoopbackGroup",
                   timeout: Duration = .seconds(2)) async -> DirectNoteError? {
            do {
                try await DirectNote.check(as: id, hostname: "sheet", to: target, groupCode: code, timeout: timeout)
                return nil
            } catch {
                return error
            }
        }

        #expect(await check(Self.target(aPort, hostname: "INDIA3")) == nil)
        #expect(await check(Self.target(aPort)) == nil)
        #expect(await check(Self.target(aPort, hostname: "india3"), code: "SomeOtherGroup") == .wrongGroupCode)
        #expect(await check(Self.target(aPort, hostname: "someone-else")) == .differentDevice(found: "india3"))
        // Nothing but certificate requests reached it: no peer, no note, no TLS connection.
        #expect(await a.peers().isEmpty)
        #expect(await a.textNotes().isEmpty)
        #expect(await a.acceptedTLSConnectionsForTest == 0)

        // No I/O for what cannot be dialled. Aimed at an address that never answers, so that a
        // dial would cost the whole 2 s.
        func silent(port: UInt16 = 42000, authPort: UInt16 = 42001, api: String = "2") -> DirectNote.Target {
            DirectNote.Target(address: Self.silentAddress, port: port, authPort: authPort, apiVersion: api)
        }
        var started = ContinuousClock.now
        #expect(await check(silent(api: "1")) == .unsupportedVersion("1"))
        #expect(await check(silent(authPort: 0)) == .unsupportedVersion("2"))
        #expect(await check(DirectNote.Target(address: "thinkbook.local", port: 42000, authPort: 42001, apiVersion: "2"))
                == .invalidRequest("not a usable address"))
        do {
            try await DirectNote.check(as: ConnectID(rawValue: ""), to: silent(), groupCode: "LoopbackGroup")
            Issue.record("checked with no identity")
        } catch {
            #expect(error == .invalidRequest("no identity to send as"))
        }
        #expect(ContinuousClock.now - started < .seconds(1))

        // Nothing listens: refused at once.
        let free = try Self.freePort()
        started = ContinuousClock.now
        guard case .unreachable = await check(Self.target(free, authPort: free)) else {
            Issue.record("a closed port was not unreachable")
            return
        }
        #expect(ContinuousClock.now - started < .seconds(1))

        // Nothing answers at all (a laptop asleep): unreachable at the 2 s cap. The design asks for
        // 2.1 s; the margin is for a full run, whose disk-image tests can stall the shared pool.
        #expect(Self.connectStaysPending(to: Self.silentAddress), "\(Self.silentAddress) answers here")
        started = ContinuousClock.now
        guard case .unreachable = await check(silent()) else {
            Issue.record("an address that never answers was not unreachable")
            return
        }
        let elapsed = ContinuousClock.now - started
        #expect(elapsed >= .milliseconds(1900))
        #expect(elapsed < .milliseconds(2500), "\(elapsed)")
        // A shorter timeout is kept to.
        started = ContinuousClock.now
        guard case .unreachable = await check(silent(), timeout: .milliseconds(700)) else {
            Issue.record("an address that never answers was not unreachable")
            return
        }
        #expect(ContinuousClock.now - started < .milliseconds(1200))

        // A device that takes the connection and then says nothing (its app hung): the cap holds
        // there too, and a longer timeout buys nothing. The request alone, cut at its budget,
        // would settle half a second later, once its client had shut down (`closeGrace`).
        let (fd, stalled) = try Self.silentListener()
        defer { close(fd) }
        for timeout in [Duration.seconds(2), .seconds(5)] {
            started = ContinuousClock.now
            guard case .unreachable = await check(Self.target(stalled, authPort: stalled), timeout: timeout) else {
                Issue.record("a device that says nothing was not unreachable")
                return
            }
            let elapsed = ContinuousClock.now - started
            #expect(elapsed >= .milliseconds(1900), "\(timeout): \(elapsed)")
            #expect(elapsed < .milliseconds(2400), "\(timeout): \(elapsed)")
        }
        #expect(await Self.directThreadsSettle(to: before))
        await a.stop()
    }

    // MARK: C7, test 8

    /// The singleton event loop group's threads, which every session uses.
    static func singletonThreads() -> Int {
        threadNames().count { $0.hasPrefix("NIO-SGLTN-") }
    }

    /// `abortNow()` on a plain thread of its own, as an expiry handler runs: how long it took, and
    /// whether both of its ports (`port`, `port + 1`) could be bound right after it returned, on
    /// that thread. Checked there and then, as the sheet's extension may be frozen then: by the
    /// time a test task resumed, the event loops would have closed the sockets in any case.
    static func timedAbort(_ s: WarpSession, port: UInt16) async -> (took: Duration, free: Bool) {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let started = ContinuousClock.now
                s.abortNow()
                let took = ContinuousClock.now - started
                continuation.resume(returning: (took, canListen(on: port) && canListen(on: port + 1)))
            }
        }
    }

    /// `body` on a plain thread of its own, as an expiry handler runs: how long it took.
    static func timed(_ body: @escaping @Sendable () -> Void) async -> Duration {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let started = ContinuousClock.now
                body()
                continuation.resume(returning: ContinuousClock.now - started)
            }
        }
    }

    /// Whether `port` can be bound and listened on, on every address, with SO_REUSEADDR as the
    /// transport sets it: what the app's session needs. Let go at once.
    static func canListen(on port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_ANY
        address.sin_port = port.bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return bound == 0 && listen(fd, 8) == 0
    }

    /// The sheet's expiry handler: `abortNow()` from another thread while an offer waits, and
    /// while the receiver pulls. It returns within its 500 ms; both ports can be bound at once;
    /// the session dials and registers nothing after it, and `start()` binds nothing; the
    /// receiver keeps nothing; and no event loop thread is left over.
    @Test(arguments: [false, true])
    func abortNowCutsEverythingAtOnce(whilePulling: Bool) async throws {
        let appID = ConnectID.generate(hostname: "phone")
        let port = Loopback.takePortPair()
        let (s, sDownloads) = try Sheet.makeSheetStyle(whilePulling ? "Juliet3" : "Kilo3", id: appID, port: port)
        let (r, rDownloads, rPort) = try Loopback.makeSession(whilePulling ? "Lima3" : "Mike3", autoAccept: whilePulling,
                                                              compression: false)
        let src = try Scratch()
        defer { Sheet.cleanUp([s, r], [sDownloads, rDownloads, src.root]) }
        // Slow enough to be cut mid-pull: 32 pieces of 1 MiB at 100 ms each.
        await r.setAfterPiece { try await Task.sleep(for: .milliseconds(100)) }
        await r.start()
        await s.start()
        try await s.connect(toAddress: "127.0.0.1:\(rPort + 1)")
        try await Loopback.until("both online") {
            let x = await Loopback.state(s, of: r.connectID)
            let y = await Loopback.state(r, of: appID)
            return x == .online && y == .online
        }
        try src.write("big.bin", Data(count: 32 << 20))
        let id = try await s.send([src.url("big.bin")], to: r.connectID, options: SendOptions(), mayStart: { true })
        let rid = TransferID(peer: appID, key: id.key)
        if whilePulling {
            try await Loopback.until("pulling") { (await Sheet.transfer(r, rid)?.bytesTransferred ?? 0) > 0 }
        } else {
            try await Loopback.until("offer at R") { await Sheet.transfer(r, rid)?.state == .waitingForPermission }
        }
        let elt = Self.directThreads(), singleton = Self.singletonThreads()
        let accepted = await r.acceptedConnectionsForTest

        let (took, free) = await Self.timedAbort(s, port: port)
        #expect(free, "a port was still held when abortNow returned")
        #expect(took < .milliseconds(550), "abortNow took \(took)")

        // Nothing dials or registers any more, nor starts.
        await #expect(throws: WarpError.notRunning) { try await s.connect(toAddress: "127.0.0.1:\(rPort + 1)") }
        await #expect(throws: WarpError.notRunning) {
            try await s.send([src.url("big.bin")], to: r.connectID, options: SendOptions())
        }
        await #expect(throws: WarpError.notRunning) { try await s.sendText("hi", to: r.connectID) }
        await s.reconnect(r.connectID)
        try await Loopback.until("the abort's stop ran") { await s.status == .stopped }
        await s.start()
        #expect(await s.status == .failed(WarpSession.aborted))
        #expect(Self.canListen(on: port) && Self.canListen(on: port + 1))

        if !whilePulling { await r.accept(rid) }
        try await Loopback.until("R's transfer ended") { await Sheet.transfer(r, rid)?.state.isActive == false }
        #expect(await Sheet.transfer(r, rid)?.state != .finished)
        let sent = try #require(await Sheet.transfer(s, id))
        // Ours, not the receiver's stop nor a raw socket error.
        #expect(sent.state == .failed(WarpSession.aborted))
        #expect(!sent.allWritten)
        #expect(!sent.deliveryConfirmed)
        #expect(await !s.hasActiveTransfers())
        try await Loopback.until("R's staging removed", timeout: 5) { Sheet.entries(rDownloads).isEmpty }

        // R's reconnects to the gone sheet are R's own; nothing reaches R from the sheet.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await r.acceptedConnectionsForTest == accepted)
        #expect(Self.directThreads() == elt)
        #expect(Self.singletonThreads() == singleton)
        await r.stop()
    }

    /// A peer that never answers a TLS close (grpc-core does not; nor does a laptop asleep) has
    /// its connection cut at once: `abortNow` cuts each connection at the socket
    /// (`Channel.closeNow`). Closed over TLS, the socket stayed open for NIOSSL's 5 s shutdown
    /// timeout, and the abort waited its whole 500 ms for it. Only the abort's synchronous part
    /// runs here, as when iOS freezes the extension before the stop it queues gets to run.
    @Test func abortCutsADeafPeerAtOnce() async throws {
        let port = Loopback.takePortPair()
        let (s, sDownloads) = try Sheet.makeSheetStyle("November3", id: ConnectID.generate(hostname: "november3"),
                                                       port: port)
        defer { Sheet.cleanUp([s], [sDownloads]) }
        await s.start()
        guard case .running = await s.status else { Issue.record("did not bind: \(await s.status)"); return }
        let peer = try await DeafTLS.client(to: port)
        defer { peer.channel.close(promise: nil) }
        try await Loopback.until("accepted") { await s.acceptedTLSConnectionsForTest == 1 }
        #expect(peer.channel.isActive)

        let started = ContinuousClock.now
        let took = await Self.timed { s.termination.terminate(waitingAtMost: WarpSession.abortWait) }
        #expect(took < .milliseconds(400), "the abort waited \(took)")
        try await Loopback.until("the peer's connection ended", timeout: 3) { peer.closedAt != nil }
        let cut = try #require(peer.closedAt) - started
        #expect(cut < .seconds(1), "\(cut)")
        await s.stop()
    }

    /// The same for the session's own links: one to a peer that never answers a TLS close is cut
    /// at once.
    @Test func abortCutsALinkToADeafPeerAtOnce() async throws {
        let port = Loopback.takePortPair()
        let (s, sDownloads) = try Sheet.makeSheetStyle("Oscar3", id: ConnectID.generate(hostname: "oscar3"), port: port)
        defer { Sheet.cleanUp([s], [sDownloads]) }
        await s.start()
        guard case .running = await s.status else { Issue.record("did not bind: \(await s.status)"); return }
        let ip = try #require(IPAddress("127.0.0.1"))
        let identity = try LocalIdentity.generate(hostname: "deaf", addresses: [ip])
        let server = try await DeafTLS.Server.start(identity: identity)
        defer { server.listener.close(promise: nil) }
        let link = try PeerLink(address: ip, port: server.port, certificatePEM: identity.certificatePEM,
                                channels: s.termination.clients, ownsChannels: false)
        _ = await s.addPeerForTest(ConnectID(rawValue: "DEAF-00000000000000000000001"), link: link, state: .online)
        // Any call makes the link connect; this one never gets an answer.
        let call = Task { _ = try? await link.warp.ping(WireCaller(), options: .timeout(.seconds(20))) }
        defer { call.cancel() }
        let peer = try await server.connection(0)
        #expect(peer.channel.isActive)

        let started = ContinuousClock.now
        let took = await Self.timed { s.termination.terminate(waitingAtMost: WarpSession.abortWait) }
        #expect(took < .milliseconds(400), "the abort waited \(took)")
        try await Loopback.until("the peer's connection ended", timeout: 3) { peer.closedAt != nil }
        let cut = try #require(peer.closedAt) - started
        #expect(cut < .seconds(1), "\(cut)")
        await s.stop()
    }

    /// `abortNow` returns once the listener has closed, so the port is free on its return even
    /// while the listener's event loop is busy (100 ms), and at its 500 ms when that loop is
    /// busier (700 ms), with the port still held. Each run blocks one of the shared event loops.
    @Test(arguments: [100, 700])
    func abortNowWaitsForTheListener(busyMilliseconds busy: Int) async throws {
        let port = Loopback.takePortPair()
        let (s, sDownloads) = try Sheet.makeSheetStyle(busy < 500 ? "Papa3" : "Quebec3",
                                                       id: ConnectID.generate(hostname: "papa3"), port: port)
        defer { Sheet.cleanUp([s], [sDownloads]) }
        await s.start()
        guard case .running = await s.status else { Issue.record("did not bind: \(await s.status)"); return }
        let listener = try #require(await s.warpListenerForTest)
        let (took, free) = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                listener.eventLoop.execute { usleep(useconds_t(busy * 1000)) }
                let started = ContinuousClock.now
                s.abortNow()
                let took = ContinuousClock.now - started
                continuation.resume(returning: (took, Self.canListen(on: port)))
            }
        }
        if busy < 500 {
            #expect(free, "abortNow returned before the listener closed (\(took))")
            #expect(took >= .milliseconds(busy / 2), "\(took)")
            #expect(took < .milliseconds(500), "\(took)")
        } else {
            #expect(!free, "the listener closed while its event loop was busy")
            #expect(took >= .milliseconds(450), "\(took)")
            try await Loopback.until("the port free once its loop is", timeout: 5) { Self.canListen(on: port) }
        }
        try await Loopback.until("stopped") { await s.status == .stopped }
    }
}

/// A TLS peer that completes its handshake and then reads nothing more, so it never answers a
/// close_notify: grpc-core treats one as "nothing to read yet", and a laptop asleep reads
/// nothing. Closed over TLS from the other side, its connection lasts until NIOSSL's shutdown
/// timeout (5 s). Its connection still ends at the other side's FIN or reset (`Peer.closedAt`).
enum DeafTLS {
    /// Drops every read. Put first in the pipeline, below the TLS handler, it keeps the other
    /// side's close_notify from that handler.
    final class DropReads: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {}
    }

    /// Once the TLS handshake is done, puts `DropReads` first and succeeds `deaf`.
    final class GoDeaf: ChannelInboundHandler {
        typealias InboundIn = NIOAny
        let deaf: EventLoopPromise<Void>
        init(_ deaf: EventLoopPromise<Void>) { self.deaf = deaf }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if let tls = event as? TLSUserEvent, case .handshakeCompleted = tls {
                do {
                    try context.pipeline.syncOperations.addHandler(DropReads(), position: .first)
                    deaf.succeed()
                } catch {
                    deaf.fail(error)
                }
            }
            context.fireUserInboundEventTriggered(event)
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            deaf.fail(error)
            context.fireErrorCaught(error)
        }

        func channelInactive(context: ChannelHandlerContext) {
            deaf.fail(ChannelError.ioOnClosedChannel)
            context.fireChannelInactive()
        }
    }

    /// One deaf connection, and when it ended.
    final class Peer: Sendable {
        let channel: any Channel
        private let closed = Mutex<ContinuousClock.Instant?>(nil)
        var closedAt: ContinuousClock.Instant? { closed.withLock { $0 } }

        init(_ channel: any Channel) {
            self.channel = channel
            channel.closeFuture.whenComplete { [self] _ in closed.withLock { $0 = .now } }
        }
    }

    /// Connects to `port` on loopback over TLS (ALPN h2, as gRPC asks; nothing verified), and
    /// returns once its handshake is done, it has gone deaf, and it has opened HTTP/2 as a gRPC
    /// client does (the preface and its SETTINGS). On NIO's shared group: the tests beside it
    /// count the threads of other groups.
    static func client(to port: UInt16) async throws -> Peer {
        var config = TLSConfiguration.makeClientConfiguration()
        config.certificateVerification = .none
        config.applicationProtocols = ["h2"]
        let context = try NIOSSLContext(configuration: config)
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let deaf = loop.makePromise(of: Void.self)
        let channel = try await ClientBootstrap(group: loop)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSSLClientHandler(context: context, serverHostname: nil))
                    try channel.pipeline.syncOperations.addHandler(GoDeaf(deaf))
                }
            }
            .connect(host: "127.0.0.1", port: Int(port)).get()
        let peer = Peer(channel)
        try await deaf.futureResult.get()
        var preface = channel.allocator.buffer(string: "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
        preface.writeBytes([0, 0, 0, 4, 0, 0, 0, 0, 0])
        try await channel.writeAndFlush(preface).get()
        return peer
    }

    /// Listens on loopback with `identity`'s certificate (ALPN h2); each connection goes deaf
    /// once its handshake is done.
    final class Server: Sendable {
        let listener: any Channel
        let port: UInt16
        private let accepted: Accepted

        private init(listener: any Channel, accepted: Accepted) {
            self.listener = listener
            port = UInt16(listener.localAddress?.port ?? 0)
            self.accepted = accepted
        }

        /// The connections it took, each with its going deaf, kept for `connection(_:)`.
        private final class Accepted: Sendable {
            let list = Mutex<[(any Channel, EventLoopFuture<Void>)]>([])
        }

        static func start(identity: LocalIdentity) async throws -> Server {
            var config = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(try NIOSSLCertificate(bytes: Array(identity.certificatePEM.utf8),
                                                                       format: .pem))],
                privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(identity.privateKeyPEM.utf8), format: .pem)))
            config.applicationProtocols = ["h2"]
            let context = try NIOSSLContext(configuration: config)
            let accepted = Accepted()
            let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let deaf = channel.eventLoop.makePromise(of: Void.self)
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                        try channel.pipeline.syncOperations.addHandler(GoDeaf(deaf))
                        accepted.list.withLock { $0.append((channel, deaf.futureResult)) }
                    }
                }
                .bind(host: "127.0.0.1", port: 0).get()
            return Server(listener: listener, accepted: accepted)
        }

        /// The connection it took `index`-th (from 0), once it has gone deaf.
        func connection(_ index: Int, within limit: Duration = .seconds(10)) async throws -> Peer {
            let end = ContinuousClock.now + limit
            while ContinuousClock.now < end {
                if let (channel, deaf) = accepted.list.withLock({ $0.count > index ? $0[index] : nil }) {
                    let peer = Peer(channel)
                    try await deaf.get()
                    return peer
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw ChannelError.connectTimeout(.seconds(10))
        }
    }
}
