// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation
import Synchronization
import Testing
@testable import OutboxKit
@testable import SheetSend
@testable import WarpCore

/// Every suite of this package, one at a time: the loopback sessions are timing-sensitive. A test
/// still running after a minute fails, and its task is cancelled. Through `Fixture.with` that
/// expires every send its fixture made, which settles it synchronously, so a `run` the test waits
/// on returns within `Options.teardown`, and an `until` ends at once; the test then fails on its
/// expectations instead of holding the run and its ports. It does not reach a hang inside the
/// settlement itself (`finishNow`), a step hook that never returns, or an await that ignores
/// cancellation (`Latch.wait`, until its safety net).
@Suite(.serialized, .timeLimit(.minutes(1))) enum SheetSendSuites {}

/// Port pairs for the sessions of one test run: one sequence from a random even base, so no two
/// sessions of a run share a pair (as the core's `LoopbackTests.takePortPair`), in a range of
/// their own.
enum TestPorts {
    private static let next = Mutex(UInt16.random(in: 44000...52000) & ~1)

    static func takePair() -> UInt16 {
        next.withLock { next in
            defer { next = next >= 60000 ? 44000 : next + 2 }
            return next
        }
    }

    /// Whether a session could bind `port` on every address now, as the app's does (SO_REUSEADDR,
    /// as the transport sets): false while another socket listens there.
    static func canBind(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0 && listen(fd, 1) == 0
    }
}

/// A count, from any thread.
final class Counter: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

/// A value set once from any thread (the `FileSend` a step hook acts on, say).
final class Box<Value: Sendable>: Sendable {
    private let value = Mutex<Value?>(nil)
    func set(_ new: Value) { value.withLock { $0 = new } }
    var current: Value? { value.withLock { $0 } }
}

/// A gate a receiver's `afterPiece` waits at until it is opened. It opens by itself after
/// `safetyNet`, so that a test whose send never settles fails on its expectations rather than
/// hanging with the receiver held.
final class Latch: Sendable {
    private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    init(safetyNet: Duration = .seconds(20)) {
        Task { [weak self] in
            try? await Task.sleep(for: safetyNet)
            self?.open()
        }
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go = state.withLock { s -> Bool in
                if !s.open { s.waiting.append(c) }
                return s.open
            }
            if go { c.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiting = [] }
            return s.waiting
        }
        waiting.forEach { $0.resume() }
    }
}

/// Every `Update` a send reported, in order.
final class Updates: Sendable {
    private let list = Mutex<[FileSend.Update]>([])
    func add(_ update: FileSend.Update) { list.withLock { $0.append(update) } }
    var all: [FileSend.Update] { list.withLock { $0 } }
    var sawWaiting: Bool { all.contains(.awaitingAccept) }
    var sawPull: Bool {
        all.contains { if case .pulling = $0 { true } else { $0 == .finishing } }
    }
}

extension WarpSession {
    func setAfterPieceForSheetTest(_ hook: @escaping @Sendable () async throws -> Void) { afterPiece = hook }
    /// The receive calls name this user-agent, so that the sheet judges this receiver as that
    /// stack (`ReceiverKind`): grpc-java's is `.other`, which no rule confirms.
    func setStartTransferUserAgentForSheetTest(_ agent: String) { startTransferUserAgent = agent }
    /// Keeps the event loop of the TLS listener busy for `duration`, as a loaded process would:
    /// `abortNow` then returns at its 500 ms cap with that listener still open.
    func blockListenerLoopForSheetTest(for duration: Duration) -> Bool {
        guard let loop = warpConnections?.listenerForTest?.eventLoop else { return false }
        let microseconds = UInt32(duration / .microseconds(1))
        loop.execute { usleep(microseconds) }
        return true
    }
    func setCurrentAddressesForSheetTest(_ addresses: @escaping @Sendable () -> [IPAddress]) { currentAddresses = addresses }
    var statusForSheetTest: ServiceStatus { status }
}

/// Waits for `check`, counted in rounds of 50 ms so a stalled pool cannot cut it short.
func until(_ what: String, timeout: Double = 20, _ check: () async -> Bool) async throws {
    for _ in 0..<Int(timeout * 20) {
        if await check() { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    if await check() { return }
    Issue.record("timed out waiting for \(what)")
    throw CancellationError()
}

/// One phone, one laptop: a temporary App Group root with an outbox, the app's identity and
/// ports, a staged share, and our own receiver on loopback, which saves a second copy of a name
/// as "name (1)" (overwrite off).
final class Fixture: Sendable {
    let root: URL
    let outbox: Outbox
    let journal: SentFilesJournal
    let leaseFile: SheetLeaseFile
    let appID: ConnectID
    /// The app's TLS port; its registration port is the next.
    let port: UInt16
    let receiver: WarpSession
    let receiverDownloads: URL
    let receiverPort: UInt16
    let receiverHost: String
    /// Darwin notification names of this test's own.
    let names: (wanted: String, released: String, outbox: String)
    let sources: URL
    private let payloads = Mutex<[String: Data]>([:])
    /// Every send `makeSend` made, to expire those still running when the test ends or is cut.
    private let sends = Mutex<[FileSend]>([])

    init(autoAccept: Bool, code: String = "SheetGroup") async throws {
        let base = FileManager.default.temporaryDirectory
            .appending(path: "sheetsend-\(UUID().uuidString)", directoryHint: .isDirectory)
        root = base.appending(path: "group", directoryHint: .isDirectory)
        receiverDownloads = base.appending(path: "laptop", directoryHint: .isDirectory)
        sources = base.appending(path: "sources", directoryHint: .isDirectory)
        do {
            for folder in [root, receiverDownloads, sources] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            outbox = try Outbox(root: root)
            journal = try SentFilesJournal(root: root)
        } catch {
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        leaseFile = SheetLeaseFile(root: root)
        appID = ConnectID.generate(hostname: "phone")
        port = TestPorts.takePair()
        receiverPort = TestPorts.takePair()
        receiverHost = "laptop\(receiverPort)"
        let tag = UUID().uuidString
        names = ("com.streamx3.warptransfer.test.\(tag).net.wanted", "com.streamx3.warptransfer.test.\(tag).net.released",
                 "com.streamx3.warptransfer.test.\(tag).outbox")
        let configuration = WarpConfiguration(groupCode: code, displayName: "Laptop", userName: "laptop",
                                              hostname: receiverHost, port: receiverPort, authPort: receiverPort + 1,
                                              downloadDirectory: receiverDownloads, autoAccept: autoAccept,
                                              overwriteExisting: false, useDiscovery: false,
                                              addressOverride: [IPAddress("127.0.0.1")!], bindAddress: "127.0.0.1")
        receiver = WarpSession(configuration: configuration, store: EphemeralStateStore())
        let receiver = receiver
        Task { for await _ in receiver.events {} }
        await receiver.start()
        guard case .running = await receiver.statusForSheetTest else {
            await receiver.stop()
            try? FileManager.default.removeItem(at: base)
            throw FixtureError.receiverDidNotStart
        }
    }

    enum FixtureError: Error { case receiverDidNotStart }

    /// Runs `body` with a fixture of its own, and cleans up after it however it ends. If the test
    /// is cancelled (the suite's time limit), every send the fixture made is expired at once.
    static func with(autoAccept: Bool, _ body: (Fixture) async throws -> Void) async throws {
        let fixture = try await Fixture(autoAccept: autoAccept)
        do {
            try await withTaskCancellationHandler {
                try await body(fixture)
            } onCancel: {
                fixture.expireUnfinishedSends()
            }
        } catch {
            await fixture.cleanUp()
            throw error
        }
        await fixture.cleanUp()
    }

    var identity: AppIdentity {
        AppIdentity(connectID: appID.rawValue, hostname: "phone", displayName: "Phone", localNetwork: .allowed,
                    port: port, authPort: port + 1)
    }

    var route: FileRoute {
        FileRoute(address: "127.0.0.1", port: receiverPort, authPort: receiverPort + 1, hostname: receiverHost)
    }

    /// Stages a share of random files, as the sheet does, and returns the job it would commit.
    func stage(_ items: [(name: String, bytes: Int)] = [("photo.bin", 300_000)]) throws -> OutboxJob {
        let id = UUID()
        try outbox.stage(id)
        var files: [OutboxJob.File] = []
        for item in items {
            var data = Data(count: item.bytes)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            let source = sources.appending(path: item.name)
            try data.write(to: source)
            let name = try outbox.addItem(copying: source, suggestedName: item.name, into: id)
            payloads.withLock { $0[name] = data }
            files.append(OutboxJob.File(name: name, bytes: UInt64(item.bytes), uti: "public.data"))
        }
        let target = OutboxJob.Target(peer: receiver.connectID.rawValue, title: "Laptop", address: "127.0.0.1")
        return OutboxJob(id: id, target: target, payload: .files(files), compress: false)
    }

    func makeSend(_ job: OutboxJob, groupCode: String? = "SheetGroup", route: FileRoute? = nil,
                  _ adjust: (inout FileSend.Options) -> Void = { _ in }) throws -> FileSend {
        try makeSend(job, groupCode: groupCode, route: route, keeping: { _ in false }, adjust)
    }

    /// `makeSend` with the sheet's keep rule (`FileSend.Request.keepsShare`).
    func makeSend(_ job: OutboxJob, groupCode: String? = "SheetGroup", route: FileRoute? = nil,
                  keeping keepsShare: @escaping @Sendable (FileSend.Reason) -> Bool,
                  _ adjust: (inout FileSend.Options) -> Void = { _ in }) throws -> FileSend {
        var options = FileSend.Options()
        options.networkWanted = names.wanted
        options.networkReleased = names.released
        options.outboxChanged = names.outbox
        options.addressOverride = [IPAddress("127.0.0.1")!]
        adjust(&options)
        let request = FileSend.Request(root: root, job: job, identity: identity, route: route ?? self.route,
                                       groupCode: { groupCode }, keepsShare: keepsShare)
        let send = try FileSend(request: request, options: options)
        sends.withLock { $0.append(send) }
        return send
    }

    /// Expires every send made here that has not finished. Synchronous, as the expiry handler: the
    /// share is settled, the ports freed, and whatever awaits its `run` gets the result.
    func expireUnfinishedSends() {
        for send in sends.withLock({ $0 }) where !send.isFinishedForTest {
            send.expire()
        }
    }

    // MARK: The receiver

    func incoming() async -> [TransferSnapshot] {
        await receiver.transfers().filter { $0.direction == .incoming && $0.id.peer == appID }
    }

    func waitingRows() async -> [TransferSnapshot] {
        await incoming().filter { $0.state == .waitingForPermission }
    }

    /// What the receiver has saved: names, without its hidden partial files.
    func received() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: receiverDownloads.path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
    }

    func payload(_ name: String) -> Data? { payloads.withLock { $0[name] } }

    /// The receiver has exactly `name`, byte for byte.
    func receivedIntact(_ name: String) -> Bool {
        guard let sent = payload(name) else { return false }
        return (try? Data(contentsOf: receiverDownloads.appending(path: name))) == sent
    }

    // MARK: The app

    /// The app's sweep, as `OutboxCoordinator.sweepSheet` runs it, `after` seconds from now.
    @discardableResult
    func appTakesOver(after seconds: TimeInterval = 0) -> Outbox.SheetSweepReport {
        outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: { self.journal.contains($0) },
                                 currentBoot: currentBootID(), now: .now.addingTimeInterval(seconds))
    }

    /// The app's own session on its ports, under its ConnectID; nil if it could not bind.
    func startApp() async throws -> WarpSession? {
        let configuration = WarpConfiguration(groupCode: "SheetGroup", displayName: "Phone", userName: "mobile",
                                              hostname: "phone", port: port, authPort: port + 1,
                                              downloadDirectory: receiverDownloads.deletingLastPathComponent(),
                                              useDiscovery: false, addressOverride: [IPAddress("127.0.0.1")!])
        let app = WarpSession(configuration: configuration, store: EphemeralStateStore(id: appID))
        Task { for await _ in app.events {} }
        await app.start()
        guard case .running = await app.statusForSheetTest else {
            await app.stop()
            return nil
        }
        return app
    }

    /// What the app's drain did: its decision for each job in ready/, and the receiver's rows it
    /// accepted, each of them waiting for an Accept when it was.
    struct Drain {
        var decisions: [UUID: ReofferDecision] = [:]
        var accepted: [TransferID] = []
    }

    /// The app sends what ReofferPolicy lets it send by itself from ready/ (a drain after the
    /// takeover). Accepts every waiting row on the receiver if `acceptAll`, the one the sheet left
    /// included.
    func appDrains(acceptAll: Bool) async throws -> Drain {
        var report = Drain()
        let listing = outbox.jobs(in: .ready)
        for job in listing.jobs {
            report.decisions[job.id] = ReofferPolicy.decide(job: job, currentBoot: currentBootID(), heldTransfer: .none,
                                                            now: .now, trigger: .automatic)
        }
        let toSend = listing.jobs.filter {
            if case .offer = report.decisions[$0.id] { true } else { false }
        }
        guard !toSend.isEmpty else { return report }
        guard let app = try await startApp() else {
            Issue.record("the app could not bind its ports")
            return report
        }
        do {
            report.accepted = try await drain(toSend, decisions: report.decisions, with: app, acceptAll: acceptAll)
        } catch {
            await app.stop()
            throw error
        }
        await app.stop()
        return report
    }

    /// Returns the receiver's rows it accepted.
    private func drain(_ toSend: [OutboxJob], decisions: [UUID: ReofferDecision], with app: WarpSession,
                       acceptAll: Bool) async throws -> [TransferID] {
        var accepted: [TransferID] = []
        if await receiver.peers().first(where: { $0.id == appID })?.state == .online {
            // The laptop redials a record of the sheet that still reads online, as it would once
            // its pings to the sheet's dead session fail. Such a record keeps its waiting rows
            // when it redials (`closeLink`), but a registration that reaches the laptop while the
            // redial holds a new link and is not yet online restarts it (`manualRegistration`),
            // and that restart fails every row still waiting ("Connection lost"). The app
            // registers on `connect(toAddress:)`, and through its nudge whenever the laptop's
            // WaitingForDuplex finds no channel for 5 s (a redial stalled on a loaded machine).
            // So the app calls the laptop only once the redial holds its channel, and learns of
            // the laptop as DNS-SD tells the real app (`discovered`), which registers nothing: its
            // WaitingForDuplex finds that channel at once, and it has no cause to nudge. The
            // laptop's own nudge goes to the app and touches no row of the laptop's. What can
            // still fail the row is the redial itself failing (`clearLink`), as it would.
            await receiver.reconnect(appID)
            try await until("the laptop's redial holds its channel") {
                let state = await receiver.peers().first { $0.id == appID }?.state
                // Online only if the laptop's nudge brought the app in first.
                return state == .awaitingDuplex || state == .online
            }
            await app.discovered(DiscoveredService(ident: receiver.connectID, hostname: receiverHost, apiVersion: "2",
                                                   authPort: receiverPort + 1, port: receiverPort, isFlush: false,
                                                   addresses: [IPAddress("127.0.0.1")!]))
        } else {
            // No record of the sheet yet, or one that is not online: the app registers with the
            // laptop, as by address, which makes the laptop dial it. A row the sheet left under
            // such a record went with its channel; the row a test looks for waits under a record
            // that reads online (`TwoProcessTests`, killed at `.offered` while asking).
            try await app.connect(toAddress: "127.0.0.1:\(receiverPort + 1)")
        }
        try await until("the app online") {
            let mine = await app.peers().first { $0.id == receiver.connectID }?.state
            let theirs = await receiver.peers().first { $0.id == appID }?.state
            return mine == .online && theirs == .online
        }
        for job in toSend {
            guard case .offer(let reuse) = decisions[job.id], case .files(let files) = job.payload else { continue }
            let items = outbox.itemsURL(job.id, in: .ready)
            let id = try await app.send(files.map { items.appending(path: $0.name) }, to: receiver.connectID,
                                        options: SendOptions(reuseKey: reuse, compress: job.compress))
            if acceptAll {
                // The app's own row, by its key: a row the sheet left may be waiting already.
                try await until("the offer listed") { await waitingRows().contains { $0.id.key == id.key } }
                for row in await waitingRows() {
                    await receiver.accept(row.id)
                    accepted.append(row.id)
                }
            }
            try await until("the app's send ended", timeout: 30) {
                await app.transfers().first { $0.id == id }?.state.isActive == false
            }
        }
        return accepted
    }

    /// Warpinator for Android's gRPC: a receiver no rule confirms (`deliveryConfirmed` false).
    static let grpcJava = "grpc-java-okhttp/1.57.2"

    /// A send still running (a test that failed or was cut short) is expired first, so that none
    /// outlives its test holding ports or keeping a `run` waiting.
    func cleanUp() async {
        expireUnfinishedSends()
        await receiver.stop()
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }
}

extension FileSendGate.Outcome {
    var isReached: Bool {
        if case .reached = self { true } else { false }
    }
}
