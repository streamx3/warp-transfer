// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import Synchronization
import WarpWire

/// A one-way latch shared between the session and a running transfer.
final class StopFlag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
    func reset() { value.withLock { $0 = false } }
}

/// How `WarpSession.send(_:to:options:)` offers a transfer. The defaults offer as
/// `send(_:to:)` does. A retry keeps them.
public struct SendOptions: Sendable, Hashable {
    /// The key to offer under instead of a new one: one an earlier run offered under in this
    /// boot. A receiver that still lists that offer takes this one as its retry and revives its
    /// row, rather than listing the items twice. Keys are uptime microseconds (`nextOpKey`), which
    /// restart at boot, so a key from before a reboot can name an older row on a peer that kept
    /// running; upstream revives such a row whatever its state, finished included, under its old
    /// names. The core cannot tell: it refuses only a key ahead of the clock, and one this
    /// session holds a transfer with the peer under (`WarpError.keyNotReusable`). The caller
    /// must check the key comes from this boot.
    public var reuseKey: UInt64?
    /// Whether to offer zlib; nil follows `WarpConfiguration.preferCompression`. Photos and
    /// videos are compressed already, and deflating them again only costs CPU.
    public var compress: Bool?

    public init(reuseKey: UInt64? = nil, compress: Bool? = nil) {
        self.reuseKey = reuseKey
        self.compress = compress
    }
}

/// Live state for one transfer. Confined to the session actor.
final class TransferRecord {
    var snapshot: TransferSnapshot
    var urls: [URL] = []
    /// Outgoing only: what it was sent with, kept for `retry`.
    var options = SendOptions()
    /// Outgoing only: asked before each pull starts (`WarpSession.send(_:to:options:mayStart:)`);
    /// kept for `retry`.
    var mayStart: (@Sendable () -> Bool)?
    /// Outgoing only: whether the latest offer said zlib. StartTransfer streams by this, not by
    /// the setting now: a receiver offered zlib asks for it and inflates every chunk.
    var offeredZlib = false
    var plan: OutgoingPlan?
    /// Incoming only: what the record keeps of the offer (`WarpSession.kept`); nil for an offer
    /// refused for its names, which keeps only `refusedNames`.
    var offer: WireOffer?
    /// Incoming only, for an offer refused for its names: those names, as a digest, so that a
    /// retry is still told apart by the items it names.
    var refusedNames: NamesDigest?
    /// Incoming only: bumped whenever a retry replaces `offer`. An automatic accept is valid
    /// only for the revision it was scheduled for.
    var offerRevision = 0
    /// Incoming only: what the kept names take in memory (`WarpSession.nameCost`,
    /// `makeRoomForOffer`). A retry names the same items, so this never changes.
    var nameCost = 0
    /// Incoming only: the job pulling this record's data, from `accept` until that job itself
    /// has ended (`receiveEnded`). That can be well after the record stopped: the writer's last
    /// steps (`IncomingWriter.finish`) cannot be interrupted, and the peer chooses how long they
    /// take. While it is set the record is busy: it is not retried, accepted again or forgotten,
    /// and what its job may still write is counted as taken (`hasRoom`). Otherwise a retry under
    /// the same key started a second job beside the first, which the free-space check never
    /// counted, the user's stop never reached and no record showed.
    var task: Task<Void, Never>?
    /// Set to stop the current job. Incoming: replaced only when a retry re-arms the record, which
    /// waits for the previous job to end, so it also tells a job whether it is still the record's
    /// own (`receiveEnded`).
    var stop = StopFlag()
    /// Outgoing only: waits, once every piece is written, until the receiver has them all
    /// (`WarpSession.sendWritten`); the record stays `.transferring` meanwhile.
    var delivery: Task<Void, Never>?
    var transferStarted: Date?
    /// When the last of its data was handed over (sends) or arrived (receives): the end of the
    /// time `LinkHistory` measures, before the settle and the commit that follow.
    var dataEnded: Date?
    /// Whether the latest run went through zlib, which the link history keeps apart.
    var linkCompressed = false
    var lastEmit = Date.distantPast

    init(_ snapshot: TransferSnapshot) { self.snapshot = snapshot }

    /// Active, or its job has not ended yet (`task`): such a record is kept.
    var isBusy: Bool { snapshot.state.isActive || task != nil }
}

/// A list of names in 128 bits, byte for byte as `WarpSession.sameNames` compares them: what a
/// record refused for its names keeps of them. As with `PathKey`, two lists share a digest only
/// by accident, and `Hasher` is seeded afresh in every process, so a peer cannot aim for one.
struct NamesDigest: Equatable {
    private let low: Int, high: Int

    init(_ names: [String]) {
        var a = Hasher(), b = Hasher()
        a.combine(0 as UInt8)
        b.combine(1 as UInt8)
        for name in names {
            var name = name
            name.withUTF8 { bytes in
                a.combine(bytes.count)
                b.combine(bytes.count)
                a.combine(bytes: UnsafeRawBufferPointer(bytes))
                b.combine(bytes: UnsafeRawBufferPointer(bytes))
            }
        }
        low = a.finalize()
        high = b.finalize()
    }
}

/// What the StartTransfer handler needs to stream an outgoing transfer.
struct SendJob: Sendable {
    let id: TransferID
    let plan: OutgoingPlan
    let blockSize: Int
    let compress: Bool
    let stop: StopFlag
    /// The stream it is served on; nil if it could not be identified.
    let delivery: Delivery?
    /// `WarpSession.afterPiece`.
    let afterPiece: @Sendable () async throws -> Void
}

extension IncomingWriter.Outcome: @unchecked Sendable {}

extension WarpSession {
    // MARK: Snapshots

    func emitTransfer(_ t: TransferRecord, force: Bool = true) {
        let now = Date()
        if !force, now.timeIntervalSince(t.lastEmit) < 0.25 { return }
        t.lastEmit = now
        if let started = t.transferStarted {
            let elapsed = max(0.001, now.timeIntervalSince(started))
            t.snapshot.bytesPerSecond = Double(t.snapshot.bytesTransferred) / elapsed
        }
        emit(.transfer(t.snapshot))
    }

    func setTransferState(_ t: TransferRecord, _ state: TransferState) {
        switch state {
        case .finished, .finishedWithWarning: recordLink(t)
        default: break
        }
        t.snapshot.state = state
        if !state.isActive { t.snapshot.bytesPerSecond = 0 }
        emitTransfer(t)
    }

    /// A finished transfer whose data took at least `LinkHistory.minimumDuration` adds its
    /// throughput to the link history, for this peer, the network it is reached on, the direction
    /// and whether zlib was used. Timed from its start to its last data (`dataEnded`), not to the
    /// state change, which comes after a sender's settle (0.3 s and more) or a receiver's pause.
    private func recordLink(_ t: TransferRecord) {
        guard let url = configuration.linkHistory, let started = t.transferStarted else { return }
        let seconds = (t.dataEnded ?? Date()).timeIntervalSince(started)
        let bytes = t.snapshot.bytesTransferred
        guard seconds >= LinkHistory.minimumDuration, bytes > 0,
              let network = NetworkKey.towards(peerTable[t.snapshot.id.peer]?.snapshot.address) else { return }
        LinkHistory(url: url).record(LinkSample(
            peer: t.snapshot.id.peer.rawValue, network: network,
            direction: t.snapshot.direction == .outgoing ? .send : .receive,
            bytes: bytes, seconds: seconds, compressed: t.linkCompressed, date: .now))
    }

    // MARK: Sending

    /// Offers files and folders to a connected peer. Returns once the offer is delivered;
    /// the data flows when the peer accepts. Returns without offering anything when the transfer
    /// was cancelled, or the session stopped, while its files were being read: the record says so.
    @discardableResult
    public func send(_ urls: [URL], to peer: ConnectID) async throws -> TransferID {
        try await send(urls, to: peer, options: SendOptions())
    }

    /// `send(_:to:)` with `options`: the key to offer under, and whether to offer compression.
    ///
    /// `mayStart`, when given, is asked each time the receiver accepts (its StartTransfer call),
    /// before a byte is read or sent, and a `retry` asks it again. True starts the pull. False
    /// refuses it: the transfer becomes `.cancelledBySender`, and the receiver's call is answered
    /// UNAVAILABLE "offer withdrawn" with nothing sent, which both upstream and our receivers take
    /// as a failed transfer. It is how a caller that withdraws an offer on its own schedule (the
    /// share sheet, which may be ending) makes sure no pull starts after it has given up: the
    /// closure and the caller's withdrawal decide under one lock of the caller's, and the
    /// session's own state cannot change in between.
    ///
    /// It runs synchronously on the session's actor, between the checks that the offer still
    /// waits and the record becoming `.transferring`, so no cancel, stop or second StartTransfer
    /// can come in between. It therefore holds the session up while it runs: it may do a little
    /// I/O (the sheet writes and syncs its job file, a few milliseconds), but it must not wait for
    /// anything that waits for the session, which would never come.
    @discardableResult
    public func send(_ urls: [URL], to peer: ConnectID, options: SendOptions,
                     mayStart: (@Sendable () -> Bool)? = nil) async throws -> TransferID {
        guard case .running = status, !stopping, !termination.isTerminated else { throw WarpError.notRunning }
        guard let p = peerTable[peer] else { throw WarpError.unknownPeer }
        guard p.snapshot.state == .online, p.link != nil else { throw WarpError.peerNotOnline }
        guard !urls.isEmpty else { throw WarpError.nothingToSend }

        let key: UInt64
        if let reused = options.reuseKey {
            // A second record under one id would replace the first, which may still be running.
            // Incoming records share the table, so their keys count too. Neither refusal leaves a
            // record, which is how a caller tells them apart (`WarpError.keyNotReusable`).
            guard transferTable[TransferID(peer: peer, key: reused)] == nil, reuseOpKey(reused) else {
                throw WarpError.keyNotReusable
            }
            key = reused
        } else {
            key = nextOpKey()
        }
        let id = TransferID(peer: peer, key: key)
        let names = urls.map(\.lastPathComponent)
        let t = TransferRecord(TransferSnapshot(
            id: id, direction: .outgoing, peerName: shownName(of: p),
            title: names.count == 1 ? names[0] : "\(names.count) items", mimeType: "application/octet-stream",
            topLevelNames: names, itemCount: UInt64(names.count), totalBytes: 0, bytesTransferred: 0,
            state: .calculating, startedAt: Date(), wouldOverwrite: false, insufficientSpace: false,
            savedItems: [], bytesPerSecond: 0))
        t.urls = urls
        t.options = options
        t.mayStart = mayStart
        transferTable[id] = t
        emitTransfer(t)
        try await prepareAndOffer(t)
        return id
    }

    /// Re-offers a failed or stopped outgoing transfer under the same key, re-reading the files.
    public func retry(_ id: TransferID) async throws {
        guard let t = transferTable[id], t.snapshot.direction == .outgoing, !t.snapshot.state.isActive else {
            throw WarpError.unknownTransfer
        }
        guard !stopping, !termination.isTerminated else { throw WarpError.notRunning }
        guard peerTable[id.peer]?.snapshot.state == .online else { throw WarpError.peerNotOnline }
        t.snapshot.bytesTransferred = 0
        t.snapshot.allWritten = false
        t.snapshot.deliveryConfirmed = false
        t.transferStarted = nil
        t.stop = StopFlag()
        setTransferState(t, .calculating)
        try await prepareAndOffer(t)
    }

    /// Reads the files and offers them. The record is `.calculating` while the files are read,
    /// which is a suspension: a `cancel`, a stop of the session or a peer's cancel can end the
    /// record meanwhile, and then nothing is offered (`stillCalculating`). Otherwise the offer
    /// would go out after its record said it never would, and an auto-accepting receiver would
    /// pull it.
    private func prepareAndOffer(_ t: TransferRecord) async throws {
        let urls = t.urls
        // This attempt's: `cancel` sets it, and `retry` and a pull replace it.
        let attempt = t.stop
        let plan: OutgoingPlan
        do {
            plan = try await Task.detached { try OutgoingPlan.build(urls: urls) }.value
            await afterPlan()
        } catch {
            guard stillCalculating(t, attempt) else { return }
            let message = switch error as? OutgoingPlan.BuildError {
            case .notFound(let p): "Not found: \(p)"
            case .unreadable(let p, let e): "Cannot read \(p): \(String(cString: strerror(e)))"
            case .empty: "Nothing to send"
            case nil: describe(error)
            }
            setTransferState(t, .failed(message))
            throw WarpError.fileError(message)
        }
        guard stillCalculating(t, attempt) else {
            log("Not offering \(t.snapshot.title): it ended while its files were read")
            return
        }
        t.plan = plan
        t.snapshot.title = plan.title
        t.snapshot.mimeType = plan.mimeType
        t.snapshot.topLevelNames = plan.topLevelNames
        t.snapshot.itemCount = plan.itemCount
        t.snapshot.totalBytes = plan.payloadBytes

        guard let link = peerTable[t.snapshot.id.peer]?.link else {
            setTransferState(t, .failed("Not connected"))
            throw WarpError.peerNotOnline
        }
        // Its own choice, else the setting as it is now; a retry asks again.
        t.offeredZlib = t.options.compress ?? configuration.preferCompression
        var offer = WireOffer()
        offer.op = opRef(t.snapshot.id.key, zlib: t.offeredZlib)
        offer.senderDisplayName = configuration.displayName
        offer.receiverDisplayName = ""
        offer.receiverIdent = t.snapshot.id.peer.rawValue
        offer.byteTotal = plan.announcedBytes
        offer.itemTotal = plan.itemCount
        offer.singleItemName = plan.title
        offer.singleItemMime = plan.mimeType
        offer.topLevelNames = plan.topLevelNames
        // Waiting before the call: an auto-accepting peer may call StartTransfer before the
        // offer RPC even returns.
        setTransferState(t, .waitingForPermission)
        do {
            _ = try await link.warp.processTransferOpRequest(offer, options: .timeout(.seconds(15)))
        } catch {
            if t.snapshot.state == .waitingForPermission {
                setTransferState(t, .failed("The device refused the offer: \(describe(error))"))
            }
            throw WarpError.rpcFailed(describe(error))
        }
        // Withdrawn while the offer was on its way: the CancelTransferOpRequest went out at once,
        // on a stream of its own, and may have overtaken the offer. Upstream handles each call on
        // a thread of its own and lists the offer only after its checks and its notification
        // (src/server.py:617-618, src/ops.py:239-271), and it drops a cancel for an op it does
        // not list (src/server.py:627-631): its row would wait for an Accept that nothing can
        // honour. So it is said again, now that the offer has been taken. Twice is harmless to
        // upstream and to our receivers. Upstream lists the offer from its main loop, just after
        // answering, so a cancel can still beat that by a hair; then its row ends when this
        // session does ("Connection has been lost").
        if t.stop === attempt, attempt.isSet, t.snapshot.state == .cancelledBySender {
            let ref = opRef(t.snapshot.id.key)
            _ = try? await link.warp.cancelTransferOpRequest(ref, options: .timeout(Self.withdrawAgainTimeout))
        }
    }

    /// Whether `t` is still the attempt `prepareAndOffer` started, still reading its files.
    private func stillCalculating(_ t: TransferRecord, _ attempt: StopFlag) -> Bool {
        t.stop === attempt && !attempt.isSet && t.snapshot.state == .calculating
    }

    /// How long `prepareAndOffer` waits for the peer to take a cancel said again.
    static let withdrawAgainTimeout: Duration = .seconds(2)

    /// StartTransfer arrived: the peer accepted one of our offers. The record's `mayStart` has
    /// the last word, here on the actor (`send(_:to:options:mayStart:)`).
    func beginSending(_ ref: WireOpRef) throws -> SendJob {
        let id = TransferID(peer: ConnectID(rawValue: ref.ident), key: ref.opKey)
        guard let t = transferTable[id], t.snapshot.direction == .outgoing, let plan = t.plan,
              t.snapshot.state == .waitingForPermission else {
            throw RPCError(code: .notFound, message: "no such pending transfer")
        }
        if let mayStart = t.mayStart, !mayStart() {
            setTransferState(t, .cancelledBySender)
            log("Refused the pull of \(t.snapshot.title): the offer was withdrawn")
            throw RPCError(code: .unavailable, message: Self.offerWithdrawn)
        }
        t.stop = StopFlag()
        t.transferStarted = Date()
        t.dataEnded = nil
        t.linkCompressed = ref.zlib && t.offeredZlib
        t.snapshot.bytesTransferred = 0
        t.snapshot.allWritten = false
        t.snapshot.deliveryConfirmed = false
        setTransferState(t, .transferring)
        let delivery = warpConnections?.take(ident: ref.ident, opKey: ref.opKey)
        if ignoresBackPressure { delivery?.hideBackPressure() }
        return SendJob(id: id, plan: plan, blockSize: configuration.blockSize,
                       compress: ref.zlib && t.offeredZlib, stop: t.stop, delivery: delivery,
                       afterPiece: afterPiece)
    }

    func sendProgress(_ id: TransferID, bytes: UInt64) {
        guard let t = transferTable[id], t.snapshot.state == .transferring else { return }
        t.snapshot.bytesTransferred = bytes
        emitTransfer(t, force: false)
    }

    func sendEnded(_ id: TransferID, bytes: UInt64, error: (any Error)?) {
        guard let t = transferTable[id] else { return }
        t.snapshot.bytesTransferred = bytes
        // A stop from either side has already set the final state.
        guard t.snapshot.state == .transferring else { emitTransfer(t); return }
        if let error {
            if termination.isTerminated {
                // Our own abort cut the stream; what it raised ("I/O on closed channel", or a
                // cancellation that would read as the receiver's stop) says nothing true.
                setTransferState(t, .failed(Self.aborted))
            } else if Self.isCancellation(error) {
                setTransferState(t, .stoppedByReceiver)
            } else {
                setTransferState(t, .failed(describe(error)))
            }
        } else if t.stop.isSet {
            setTransferState(t, .stoppedBySender)
        } else {
            setTransferState(t, .finished)
        }
    }

    /// The StartTransfer handler for `job` has stopped writing: after its last piece (`complete`),
    /// or early, because a stop from either side or the session's own cut the run short
    /// (`PieceSource.run`). True when it should end the stream normally, which a stop since then
    /// rules out; for a grpc-core receiver only once its delivery releases the trailers
    /// (`Delivery.trailersReleased`). Decided here, on the actor, so that a session stop either
    /// fails the send first or leaves it to its delivery. The record stays `.transferring` until
    /// the receiver has everything (`deliveryEnded`).
    ///
    /// `allWritten` is set only for a complete run: a send stopped partway through was not all
    /// written, whatever ends it, and the receiver removes what it had of it.
    func sendWritten(_ job: SendJob, bytes: UInt64, complete: Bool) -> Bool {
        if complete, let t = transferTable[job.id], t.stop === job.stop {
            t.snapshot.allWritten = true
            t.dataEnded = Date()
        }
        guard !job.stop.isSet else {
            sendEnded(job.id, bytes: bytes, error: nil)
            return false
        }
        guard let t = transferTable[job.id], t.stop === job.stop else { return true }
        t.snapshot.bytesTransferred = bytes
        guard t.snapshot.state == .transferring else { emitTransfer(t); return true }
        guard let delivery = job.delivery else {
            // Not seen in practice: the stream is registered before its handler can run. Nothing
            // would tell when the receiver has it all (upstream's app can be thousands of files
            // behind its TCP stack), so it is not reported finished on the word of this side;
            // and the stream ends with an error, so that both sides call it failed.
            log("Could not follow the delivery of \(t.snapshot.title); failing it")
            setTransferState(t, .failed("Could not follow the delivery to the other device"))
            return false
        }
        emitTransfer(t)
        let id = job.id, stop = job.stop, limit = stallLimit, firstRead = firstReadLimit, settle = deliverySettle
        // Before the handler can end the stream: its trailers may have to wait for the receiver.
        delivery.holdTrailersIfNeeded()
        t.delivery = Task { [weak self] in
            let outcome = await delivery.wait(stallLimit: limit, firstReadLimit: firstRead, settle: settle)
            // A receiver that stops resets the stream, then says so (StopTransfer, which ends
            // this wait): give that a moment to land before calling it a cut.
            if outcome == .cut { try? await Task.sleep(for: .milliseconds(500)) }
            await self?.deliveryEnded(id, stop: stop, outcome)
        }
        return true
    }

    func deliveryEnded(_ id: TransferID, stop: StopFlag, _ outcome: Delivery.Outcome) {
        guard let t = transferTable[id], t.stop === stop else { return }
        t.delivery = nil
        // A stop from either side has set the final state already.
        guard t.snapshot.state == .transferring, !stop.isSet else { return }
        // Cut by our own abort: whatever the delivery saw of it is our doing, and nothing can
        // tell the peer any more. A delivery that ended before the abort keeps its outcome.
        if termination.isTerminated, outcome != .delivered, outcome != .settled {
            setTransferState(t, .failed(Self.aborted))
            return
        }
        switch outcome {
        case .delivered:
            t.snapshot.deliveryConfirmed = true
            setTransferState(t, .finished)
        case .settled:
            // Finished as before, but only by the settle: nothing exact says the receiver's app
            // has it all (`TransferSnapshot.deliveryConfirmed`).
            setTransferState(t, .finished)
        case .cut:
            setTransferState(t, .failed("The transfer was cut off before the other device had all of it"))
        case .connectionLost:
            setTransferState(t, .failed("Connection lost before the other device confirmed it had all of it"))
        case .stalled:
            setTransferState(t, .failed("The other device stopped taking data"))
            // The reset alone leaves upstream's row "transferring": it waits for the sender to
            // say why. Failed, as a send that fails while writing says by its status.
            if let link = peerTable[id.peer]?.link {
                var halt = WireHalt()
                halt.op = opRef(id.key)
                halt.failed = true
                Task { _ = try? await link.warp.stopTransfer(halt, options: .timeout(.seconds(10))) }
            }
        case .stopped:
            setTransferState(t, .failed("Stopped before the other device confirmed it had all of it"))
        }
    }

    // MARK: Receiving

    /// ProcessTransferOpRequest: a peer offers us something. A session that takes nothing
    /// (`WarpConfiguration.acceptsIncoming` off) refuses every offer first, with UNAVAILABLE
    /// "not receiving", and keeps nothing.
    func offerReceived(_ offer: WireOffer) throws {
        guard configuration.acceptsIncoming else {
            throw RPCError(code: .unavailable, message: Self.notReceiving)
        }
        // Nothing would end it: the stop has failed every offer already.
        guard !stopping else { throw RPCError(code: .unavailable, message: "stopping") }
        let peer = ConnectID(rawValue: offer.op.ident)
        guard let p = peerTable[peer] else {
            throw RPCError(code: .notFound, message: "unknown sender")
        }
        // Only from a peer whose certificate opened with our group code and that we hold a
        // channel to. A record alone proves nothing: RegisterService is plaintext and makes one
        // for any ident it is told, and the TLS port asks for no client certificate, so a host
        // without the group code could otherwise leave offers here. Deployed senders offer only
        // after their duplex check passed, and that needs our channel to them.
        guard hasChannel(to: offer.op.ident) else {
            throw RPCError(code: .failedPrecondition, message: "not connected")
        }
        let id = TransferID(peer: peer, key: offer.op.opKey)
        let problem = Self.offerProblem(offer)
        // An offer refused for its names keeps none of them (it is listed by its title alone):
        // they are the peer's to choose, at any count and length a request carries, and are
        // never used. 16 offers of 1.3 million empty names each once held 400 MiB.
        let keepsNames = Self.namesProblem(offer.topLevelNames) == nil
        if let existing = transferTable[id] {
            // Same key again: the sender is retrying, and may have re-read changed files. The
            // retry is what gets written, so it is what the user sees and what is checked.
            guard existing.snapshot.direction == .incoming, existing.snapshot.state != .transferring else { return }
            // Stopped, but its job has not ended yet (see `TransferRecord.task`): the record
            // cannot take another job until it has.
            guard existing.task == nil else {
                throw RPCError(code: .unavailable, message: "the previous attempt is still ending; try again")
            }
            // But it must offer the same items. The names are what the user was asked about,
            // what an overwrite would replace, and what an accept already on its way agreed to;
            // a sender that retries never changes them (its items are the same files).
            let sameItems = if let previous = existing.offer {
                Self.sameNames(previous.topLevelNames, offer.topLevelNames)
            } else {
                existing.refusedNames == NamesDigest(offer.topLevelNames)
            }
            guard sameItems else {
                if existing.snapshot.state == .waitingForPermission {
                    setTransferState(existing, .failed("The device changed what it offered"))
                }
                log("Refused a retried offer from \(p.snapshot.title) that names other items")
                throw RPCError(code: .invalidArgument, message: "a retried offer must name the same items")
            }
            // The same names, so they are kept or not as before, and `nameCost` still holds.
            existing.offer = keepsNames ? Self.kept(offer) : nil
            existing.offerRevision += 1
            existing.stop = StopFlag()
            existing.snapshot.bytesTransferred = 0
            existing.snapshot.title = Self.title(of: offer.topLevelNames)
            existing.snapshot.mimeType = Self.keptMime(offer.singleItemMime)
            existing.snapshot.topLevelNames = keepsNames ? offer.topLevelNames : []
            existing.snapshot.itemCount = offer.itemTotal
            existing.snapshot.totalBytes = offer.byteTotal
            if let problem {
                refuseUnsafeOffer(existing, from: p, problem)
                return
            }
            refreshChecks(existing)
            setTransferState(existing, .waitingForPermission)
            maybeAutoAccept(existing)
            return
        }

        let names = keepsNames ? offer.topLevelNames : []
        let cost = Self.nameCost(names)
        guard cost <= Self.maxNameBytesPerOffer else {
            log("Refused an offer from \(p.snapshot.title) whose \(names.count) names take \(cost >> 20) MiB")
            throw RPCError(code: .resourceExhausted,
                           message: "an offer's names may take at most \(Self.maxNameBytesPerOffer >> 20) MiB")
        }
        guard makeRoomForOffer(from: peer, cost: cost) else {
            log("Refused an offer from \(p.snapshot.title): too many offers are waiting")
            throw RPCError(code: .resourceExhausted,
                           message: "too many offers are waiting for an answer; try again once some are answered")
        }
        let t = TransferRecord(TransferSnapshot(
            id: id, direction: .incoming, peerName: shownName(of: p),
            title: Self.title(of: offer.topLevelNames),
            mimeType: Self.keptMime(offer.singleItemMime), topLevelNames: names, itemCount: offer.itemTotal,
            totalBytes: offer.byteTotal, bytesTransferred: 0, state: .waitingForPermission, startedAt: Date(),
            wouldOverwrite: false, insufficientSpace: false, savedItems: [], bytesPerSecond: 0))
        if keepsNames {
            t.offer = Self.kept(offer)
        } else {
            t.refusedNames = NamesDigest(offer.topLevelNames)
        }
        t.nameCost = cost
        transferTable[id] = t

        if let problem {
            refuseUnsafeOffer(t, from: p, problem)
            return
        }
        refreshChecks(t)
        emitTransfer(t)
        log("\(t.snapshot.peerName) offers \(t.snapshot.title) (\(offer.itemTotal) items, \(offer.byteTotal) bytes)")
        maybeAutoAccept(t)
    }

    /// The checks every offer, first or retried, must pass before the user sees it. The writer
    /// checks the names again when the data arrives.
    static func isAcceptableOffer(_ offer: WireOffer) -> Bool { offerProblem(offer) == nil }

    /// Why `offer` fails those checks, for the log; nil when it passes.
    static func offerProblem(_ offer: WireOffer) -> String? {
        if let problem = namesProblem(offer.topLevelNames) { return problem }
        if offer.itemTotal == 0 || offer.itemTotal > maxItemsPerOffer { return "it announces \(offer.itemTotal) items" }
        if offer.byteTotal > IncomingWriter.maxOfferedBytes { return "it announces \(offer.byteTotal) bytes" }
        return nil
    }

    /// The part of `offerProblem` about the names themselves.
    static func namesProblem(_ names: [String]) -> String? {
        if names.isEmpty { return "it names nothing" }
        if names.count > maxTopLevelNames { return "it names \(names.count) items" }
        if let bad = names.first(where: { !PathRules.isValidComponent($0) }) {
            return "\(shortened(bad).debugDescription) is not a safe file name"
        }
        return nil
    }

    /// What a record keeps of an offer: what an accept and a retry use, and nothing else. The
    /// other fields (the names the sender gives itself and us, a single item's name and type,
    /// and fields this build does not know) are the peer's to fill up to the size of a request,
    /// and none was counted: 64 offers carrying a 3.9 MB type held 238 MiB.
    static func kept(_ offer: WireOffer) -> WireOffer {
        var op = WireOpRef()
        op.ident = offer.op.ident
        op.opKey = offer.op.opKey
        op.zlib = offer.op.zlib
        var kept = WireOffer()
        kept.op = op
        kept.byteTotal = offer.byteTotal
        kept.itemTotal = offer.itemTotal
        kept.topLevelNames = offer.topLevelNames
        return kept
    }

    /// The offered MIME type, if it could be one (a type and subtype of at most 127 characters
    /// each); the generic type otherwise.
    static func keptMime(_ mime: String) -> String {
        mime.utf8.count <= 255 ? mime : "application/octet-stream"
    }

    /// Byte for byte: two spellings of a name that Swift calls equal can still be two files.
    static func sameNames(_ a: [String], _ b: [String]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    /// What the user is asked about: built from the names that will be written, never from the
    /// offer's `singleItemName`, which nothing ties to them (an offer could be shown as
    /// "holiday.jpg" and replace the user's "Documents" folder). Upstream fills that field with
    /// the file's name for one file, and with "N files" otherwise, even for a single folder; one
    /// name is shown as itself, and several by their first few, so a title stays short however
    /// many are offered.
    ///
    /// Each name is shown as `TerminalText` makes it safe: a file name may hold controls, line
    /// breaks and bidi overrides, and the apps lay a title out by the Unicode bidi rules, so the
    /// name "holiday\u{202E}gpj.app", an app, read as "holidayppa.jpg". They are made visible
    /// instead; the names written are untouched.
    static func title(of names: [String]) -> String {
        guard names.count > 1 else { return names.first.map(shown) ?? "" }
        let listed = names.prefix(3).map(shown).joined(separator: ", ")
        return names.count > 3 ? "\(listed) and \(names.count - 3) more" : listed
    }

    private static func shown(_ name: String) -> String { TerminalText.sanitized(shortened(name)) }

    /// The name a transfer with `p` is listed under: the connected device's own, never the name
    /// an offer claims (the TLS port authenticates no caller, and a connected peer's ident is
    /// public), made safe to show as titles are.
    func shownName(of p: PeerRecord) -> String {
        TerminalText.sanitized(p.snapshot.title.isEmpty ? p.snapshot.id.rawValue : p.snapshot.title)
    }

    /// At most 255 scalars of `name`: names to be written have at most 255 bytes, but a title
    /// is made before an offer's names are checked.
    private static func shortened(_ name: String) -> String {
        let scalars = name.unicodeScalars
        return scalars.count <= 255 ? name : String(String.UnicodeScalarView(scalars.prefix(255)))
    }

    /// What `names` keep in memory, erring high: each name its 16-byte slot in the array, and a
    /// name of more than 15 UTF-8 bytes (shorter ones live in the slot itself) a heap buffer of
    /// a 32-byte header, its bytes and a NUL, allocated in 16-byte steps. Counting the bytes of
    /// the names alone counted an empty name as nothing.
    static func nameCost(_ names: [String]) -> Int {
        names.reduce(0) { total, name in
            let n = name.utf8.count
            return total + 16 + (n <= 15 ? 0 : (n + 33 + 15) & ~15)
        }
    }

    private func refuseUnsafeOffer(_ t: TransferRecord, from p: PeerRecord, _ problem: String) {
        setTransferState(t, .failed("The offer contains unsafe file names"))
        log("Refused an offer from \(p.snapshot.title): \(problem)")
        let ref = opRef(t.snapshot.id.key)
        if let link = p.link {
            Task { _ = try? await link.warp.cancelTransferOpRequest(ref, options: .timeout(.seconds(10))) }
        }
    }

    /// The checks shown with an offer. An automatic accept applies them again when it runs.
    private func refreshChecks(_ t: TransferRecord) {
        let dir = configuration.downloadDirectory
        t.snapshot.insufficientSpace = !hasRoom(for: t)
        // The writer's own test, which does not follow links: a dangling or looping symlink
        // under an offered name is replaced on overwrite too, so it must raise the question.
        t.snapshot.wouldOverwrite = IncomingWriter.anyEntryExists(in: dir, named: t.snapshot.topLevelNames)
    }

    /// Whether the download volume can take `t` and still keep the reserve. What an offer may
    /// take is its `IncomingWriter.spaceBudget`: its bytes, and for every item a share of whole
    /// blocks and metadata, since a file of one byte takes a block and more (an offer of
    /// 0 bytes and 62,000 one-byte files once took 270 MiB past the reserve). Every receive job
    /// still running may take the rest of its budget, which the volume does not show yet, so
    /// that is counted as taken: by job, not by state, since a stopped record's job may not
    /// have ended yet. Space that cannot be measured counts as too little: the user is asked.
    private func hasRoom(for t: TransferRecord) -> Bool {
        let dir = configuration.downloadDirectory
        guard let free = freeSpace(dir) else { return false }
        let allocation = FreeSpace.allocation(at: dir)
        func budget(_ s: TransferSnapshot) -> UInt64 {
            IncomingWriter.spaceBudget(bytes: s.totalBytes, items: s.itemCount, allocation: allocation)
        }
        // Totals are the peers' to choose and the reserve the user's: a sum that does not fit
        // is certainly more than there is.
        var needed = configuration.minimumFreeSpace, overflow = false
        func add(_ n: UInt64) {
            let (sum, over) = needed.addingReportingOverflow(n)
            needed = sum
            overflow = overflow || over
        }
        add(budget(t.snapshot))
        for other in transferTable.values where other.snapshot.direction == .incoming && other.task != nil {
            // What it has written is on the volume already; the rest of its budget is not.
            let whole = budget(other.snapshot)
            add(whole - min(whole, other.snapshot.bytesTransferred))
        }
        return !overflow && free >= needed
    }

    /// Room for one more incoming record from `peer`, whose names take `cost` (`nameCost`):
    /// at most `maxOffersPerPeer` records and `maxNameBytesPerPeer` of names are kept per peer,
    /// and `maxIncomingRecords` and `maxNameBytesKept` for all peers together, whatever their
    /// state. Past that the oldest records that are over (refused, declined, withdrawn, failed
    /// or finished) are forgotten, the peer's own first. Every record keeps its names, and a
    /// peer could otherwise pile up records without end by having its offers refused or
    /// withdrawing them, or hold a gigabyte in 64 waiting offers of 100,000 long names each.
    /// The caps for all peers matter because idents are not scarce: a name that never comes
    /// online can still leave offers while our duplex check runs (a host relaying both ports to
    /// a member), and each new name had a fresh allowance, so failed records of 20 names held
    /// 1,280. False when the records that are still active leave no room; nothing is forgotten
    /// then.
    private func makeRoomForOffer(from peer: ConnectID, cost: Int) -> Bool {
        struct Tally {
            var count = 1, bytes: Int
            mutating func add(_ t: TransferRecord, _ sign: Int = 1) {
                count += sign
                bytes += sign * t.nameCost
            }
        }
        let held = transferTable.values.filter { $0.snapshot.direction == .incoming }
        var all = Tally(bytes: cost), own = Tally(bytes: cost)
        for t in held {
            all.add(t)
            if t.snapshot.id.peer == peer { own.add(t) }
        }
        let ownCaps = (Self.maxOffersPerPeer, Self.maxNameBytesPerPeer)
        let allCaps = (Self.maxIncomingRecords, Self.maxNameBytesKept)
        func over(_ t: Tally, _ caps: (Int, Int)) -> Bool { t.count > caps.0 || t.bytes > caps.1 }
        var forget: [TransferRecord] = []
        var forgotten: Set<TransferID> = []
        let done = held.filter { !$0.isBusy }.sorted { $0.snapshot.startedAt < $1.snapshot.startedAt }
        for t in done where t.snapshot.id.peer == peer && over(own, ownCaps) {
            forget.append(t)
            forgotten.insert(t.snapshot.id)
            own.add(t, -1)
            all.add(t, -1)
        }
        for t in done where !forgotten.contains(t.snapshot.id) && over(all, allCaps) {
            forget.append(t)
            all.add(t, -1)
            if t.snapshot.id.peer == peer { own.add(t, -1) }
        }
        guard !over(own, ownCaps), !over(all, allCaps) else { return false }
        for t in forget {
            transferTable[t.snapshot.id] = nil
            emit(.transferRemoved(t.snapshot.id))
        }
        return true
    }

    private func maybeAutoAccept(_ t: TransferRecord) {
        guard configuration.autoAccept || configuration.autoAcceptPeers.contains(t.snapshot.id.peer),
              !groupKey.isInsecureDefault, !t.snapshot.insufficientSpace,
              !t.snapshot.wouldOverwrite || !configuration.overwriteExisting else { return }
        let id = t.snapshot.id, revision = t.offerRevision
        Task { await self.accept(id, automaticallyFor: revision) }
    }

    /// Accepts an incoming offer and starts pulling the data. A retry may have refreshed the
    /// offer since it was shown, but never its items (`offerReceived` refuses that), so this
    /// always applies to the names the user was asked about.
    public func accept(_ id: TransferID) async {
        await accept(id, automaticallyFor: nil)
    }

    /// `revision` is set for an automatic accept, which applies only to the offer revision
    /// `maybeAutoAccept` judged: a retry that arrives before this task runs replaces the offer
    /// and is judged on its own. An automatic accept also never replaces anything. It is
    /// scheduled only when no offered name was taken (or overwriting is off), so it never
    /// agreed to an overwrite, and a name taken since then is kept as it is.
    func accept(_ id: TransferID, automaticallyFor revision: Int?) async {
        guard !termination.isTerminated else { return }
        guard let t = transferTable[id], t.snapshot.direction == .incoming,
              t.snapshot.state == .waitingForPermission, t.task == nil, let offer = t.offer else { return }
        if let revision {
            guard revision == t.offerRevision else { return }
            // Judged again now: transfers accepted since the offer arrived (the automatic
            // accept of an offer just before it, say) have claimed their share of the space,
            // and the volume may have filled. Too little now, and the offer waits for the user.
            refreshChecks(t)
            guard !t.snapshot.insufficientSpace else {
                emitTransfer(t)
                return
            }
        }
        // A pull needs only our channel to the sender. An offer can arrive while we still wait
        // for the sender to connect back (awaitingDuplex): it saw the duplex first and offered
        // at once. Upstream pulls over its channel then too (src/remote.py:236-239). Offers are
        // taken only over a channel to a member's certificate (`hasChannel`).
        guard let p = peerTable[id.peer], p.snapshot.state == .online || p.snapshot.state == .awaitingDuplex,
              let link = p.link else {
            setTransferState(t, .failed("Not connected"))
            return
        }
        let agreed = offer.op.zlib && configuration.preferCompression
        let ref = opRef(id.key, zlib: agreed)
        let job = ReceiveJob(id: id, link: link, ref: ref, destination: configuration.downloadDirectory,
                             names: offer.topLevelNames, count: offer.itemTotal, bytes: offer.byteTotal,
                             decompress: agreed, overwrite: revision == nil && configuration.overwriteExisting,
                             replaceable: keptFromCuts[id.peer] ?? [], stop: t.stop)
        t.transferStarted = Date()
        t.dataEnded = nil
        t.linkCompressed = agreed
        setTransferState(t, .transferring)
        t.task = Task { [weak self] in await self?.runReceive(job) }
    }

    /// Declines an incoming offer.
    public func decline(_ id: TransferID) async {
        await decline(id, rpcTimeout: Self.defaultRPCTimeout)
    }

    /// `decline`, telling the peer within `rpcTimeout`.
    func decline(_ id: TransferID, rpcTimeout: Duration) async {
        guard let t = transferTable[id], t.snapshot.direction == .incoming,
              t.snapshot.state == .waitingForPermission else { return }
        setTransferState(t, .cancelledByReceiver)
        let ref = opRef(id.key)
        if let link = peerTable[id.peer]?.link {
            _ = try? await link.warp.cancelTransferOpRequest(ref, options: .timeout(rpcTimeout))
        }
    }

    struct ReceiveJob: Sendable {
        let id: TransferID
        let link: PeerLink
        let ref: WireOpRef
        let destination: URL
        let names: [String]
        let count: UInt64
        let bytes: UInt64
        let decompress: Bool
        let overwrite: Bool
        let replaceable: [IncomingWriter.KeptItem]
        let stop: StopFlag
    }

    nonisolated func runReceive(_ job: ReceiveJob) async {
        let result: Result<IncomingWriter.Outcome, any Error>
        // The items a cut kept (`IncomingWriter.abort()`).
        let kept = KeptItems()
        let afterPiece = await self.afterPiece
        let metadata: Metadata = await self.startTransferUserAgent.map { ["user-agent": .string($0)] } ?? [:]
        do {
            result = .success(try await job.link.warp.startTransfer(job.ref, metadata: metadata) { response in
                let writer = try IncomingWriter(destination: job.destination, opKey: job.id.key,
                                                topLevelNames: job.names, expectedCount: job.count,
                                                offeredBytes: job.bytes, decompress: job.decompress,
                                                overwrite: job.overwrite, replaceable: job.replaceable)
                do {
                    var lastReport = ContinuousClock.now
                    for try await piece in response.messages {
                        if job.stop.isSet { throw CancellationError() }
                        try writer.receive(piece)
                        try await afterPiece()
                        if ContinuousClock.now - lastReport > .milliseconds(250) {
                            lastReport = .now
                            await self.receiveProgress(job, bytes: writer.bytesWritten)
                        }
                    }
                    await self.receiveProgress(job, bytes: writer.bytesWritten)
                    await self.receiveDataEnded(job)
                    // Deployed senders end the stream normally when their user stops a
                    // transfer, and send StopTransfer alongside. Give that a moment to land
                    // before committing what might be a cut-off file.
                    try await Task.sleep(for: .milliseconds(500))
                    if job.stop.isSet { throw CancellationError() }
                    await self.beforeFinish()
                    return try writer.finish(isStopped: { job.stop.isSet })
                } catch {
                    kept.urls.withLock { $0 = writer.abort() }
                    kept.placed.withLock { $0 = writer.placed }
                    throw error
                }
            })
        } catch {
            result = .failure(error)
        }
        await receiveEnded(job, result, kept: kept.urls.withLock { $0 })
        await rememberKept(job.id.peer, kept.placed.withLock { $0 })
    }

    final class KeptItems: Sendable {
        let urls = Mutex<[URL]>([])
        let placed = Mutex<[IncomingWriter.KeptItem]>([])
    }

    /// After a receive from `peer`: forgets the kept items replaced or changed since, and adds
    /// `placed`, the items a cut of it left in place.
    func rememberKept(_ peer: ConnectID, _ placed: [IncomingWriter.KeptItem]) {
        let kept = (keptFromCuts[peer] ?? []).filter(\.isStillThere) + placed
        keptFromCuts[peer] = kept.isEmpty ? nil : Array(kept.suffix(1000))
    }

    /// Whether `job` is the one `t` runs now. A record gets a new stop flag, and so a new job,
    /// only once its previous job has ended (`TransferRecord.task`), so this holds for a job's
    /// whole life; checked anyway, so that a job can never report on another's record.
    private func isCurrentJob(_ job: ReceiveJob, of t: TransferRecord) -> Bool { t.stop === job.stop }

    /// The last piece arrived: the end of the time the link history measures (`recordLink`).
    func receiveDataEnded(_ job: ReceiveJob) {
        guard let t = transferTable[job.id], isCurrentJob(job, of: t) else { return }
        t.dataEnded = Date()
    }

    func receiveProgress(_ job: ReceiveJob, bytes: UInt64) {
        guard let t = transferTable[job.id], isCurrentJob(job, of: t), t.snapshot.state == .transferring else { return }
        t.snapshot.bytesTransferred = bytes
        emitTransfer(t, force: false)
    }

    /// Every receive job ends here, once, however it ended; only then is its record free again.
    ///
    /// `kept`: the items a cut saved (`IncomingWriter.abort()`); the state stays what the cut made
    /// it, and the record lists them in `savedItems`, its failure reason saying how many.
    func receiveEnded(_ job: ReceiveJob, _ result: Result<IncomingWriter.Outcome, any Error>,
                      kept: [URL] = []) async {
        guard let t = transferTable[job.id], isCurrentJob(job, of: t) else { return }
        t.task = nil
        defer { if !kept.isEmpty { emitTransfer(t) } }
        if !kept.isEmpty {
            t.snapshot.savedItems = kept
            log("Kept \(kept.count) of \(job.names.count) items of \(t.snapshot.title) from a cut transfer")
        }
        let keptNote = kept.isEmpty ? "" : " (\(kept.count) of \(job.names.count) items saved)"
        switch result {
        case .success(let outcome):
            // Even if a stop arrived while the items were being moved into place: they are
            // there now, and the record says so.
            receiveFinished(t, outcome)
        case .failure where job.stop.isSet:
            // Stopped, by either side or by the session, whose stop already set the state. A
            // rejection then is only the stop showing (`IncomingWriter.Rejection.stopped`).
            return
        case .failure(let rejection as IncomingWriter.Rejection):
            await receiveFailed(t, "Rejected incoming data: \(rejection)" + keptNote, tellPeer: true)
        case .failure(let error):
            await receiveFailed(t, describe(error) + keptNote, tellPeer: !Self.isCancellation(error))
        }
    }

    private func receiveFinished(_ t: TransferRecord, _ outcome: IncomingWriter.Outcome) {
        t.snapshot.savedItems = outcome.savedItems
        if outcome.warnings.isEmpty {
            setTransferState(t, .finished)
        } else {
            setTransferState(t, .finishedWithWarning(outcome.warnings.joined(separator: " ")))
        }
        log("Received \(t.snapshot.title) from \(t.snapshot.peerName)")
    }

    private func receiveFailed(_ t: TransferRecord, _ reason: String, tellPeer: Bool) async {
        guard t.snapshot.state == .transferring else { return }
        setTransferState(t, .failed(reason))
        log("Receiving \(t.snapshot.title) failed: \(reason)")
        let id = t.snapshot.id
        if tellPeer, let link = peerTable[id.peer]?.link {
            var halt = WireHalt()
            halt.op = opRef(id.key)
            halt.failed = true
            _ = try? await link.warp.stopTransfer(halt, options: .timeout(.seconds(10)))
        }
    }

    // MARK: Cancelling and stopping

    /// Withdraws an outgoing offer, declines an incoming one, or stops a running transfer, and
    /// returns the state the transfer ended in; nil for a transfer this session does not hold.
    ///
    /// The state changes at once, before the peer is told: a StartTransfer arriving meanwhile
    /// finds the offer withdrawn. Telling the peer (CancelTransferOpRequest, or StopTransfer for a
    /// running transfer) waits at most `rpcTimeout`, and its outcome changes nothing here: a peer
    /// that never answers costs `rpcTimeout`, not more. A transfer that has ended already is left
    /// as it is, with no call, and its state returned: a send that `.finished` stays finished,
    /// and one refused by its `mayStart` stays `.cancelledBySender` (its receiver's pull was
    /// answered "offer withdrawn" then).
    ///
    /// The state returned is final. A send cancelled while its files are still being read
    /// (`.calculating`) is never offered, and the peer is not told, as it has heard of nothing;
    /// one cancelled while its offer is on its way is withdrawn again once the peer has taken the
    /// offer (`prepareAndOffer`).
    @discardableResult
    public func cancel(_ id: TransferID, rpcTimeout: Duration = WarpSession.defaultRPCTimeout) async -> TransferState? {
        guard let t = transferTable[id] else { return nil }
        let link = peerTable[id.peer]?.link
        switch (t.snapshot.direction, t.snapshot.state) {
        case (.incoming, .waitingForPermission):
            await decline(id, rpcTimeout: rpcTimeout)
        case (.outgoing, .calculating):
            // No offer has gone out for this attempt: the files are still being read, and
            // nothing is offered once this is set (`prepareAndOffer`). Nothing to tell the peer.
            t.stop.set()
            setTransferState(t, .cancelledBySender)
        case (.outgoing, .waitingForPermission):
            // Marks the attempt withdrawn: if the offer is still on its way, `prepareAndOffer`
            // says this again once it has been taken.
            t.stop.set()
            setTransferState(t, .cancelledBySender)
            let ref = opRef(id.key)
            _ = try? await link?.warp.cancelTransferOpRequest(ref, options: .timeout(rpcTimeout))
        case (.outgoing, .transferring):
            t.stop.set()
            t.delivery?.cancel()
            t.delivery = nil
            setTransferState(t, .stoppedBySender)
            await sendStop(id, link: link, rpcTimeout: rpcTimeout)
        case (.incoming, .transferring):
            t.stop.set()
            t.task?.cancel()
            setTransferState(t, .stoppedByReceiver)
            await sendStop(id, link: link, rpcTimeout: rpcTimeout)
        default:
            break
        }
        // The record itself: it may have been forgotten from the table meanwhile.
        return t.snapshot.state
    }

    /// How long `cancel` and `decline` wait for the peer to hear of it, by default.
    public static let defaultRPCTimeout: Duration = .seconds(10)

    private func sendStop(_ id: TransferID, link: PeerLink?, rpcTimeout: Duration) async {
        var halt = WireHalt()
        halt.op = opRef(id.key)
        halt.failed = false
        _ = try? await link?.warp.stopTransfer(halt, options: .timeout(rpcTimeout))
    }

    /// CancelTransferOpRequest from the peer: it withdrew or declined an offer.
    func remoteCancelled(_ ref: WireOpRef) {
        let id = TransferID(peer: ConnectID(rawValue: ref.ident), key: ref.opKey)
        guard let t = transferTable[id], t.snapshot.state == .waitingForPermission || t.snapshot.state == .calculating else { return }
        setTransferState(t, t.snapshot.direction == .outgoing ? .cancelledByReceiver : .cancelledBySender)
    }

    /// StopTransfer from the peer.
    func remoteStopped(_ halt: WireHalt) {
        let id = TransferID(peer: ConnectID(rawValue: halt.op.ident), key: halt.op.opKey)
        guard let t = transferTable[id] else { return }
        guard t.snapshot.state == .transferring || t.snapshot.state == .waitingForPermission else { return }
        t.stop.set()
        t.task?.cancel()
        t.delivery?.cancel()
        t.delivery = nil
        if halt.failed {
            setTransferState(t, .failed("The other device reported an error"))
        } else {
            setTransferState(t, t.snapshot.direction == .outgoing ? .stoppedByReceiver : .stoppedBySender)
        }
    }

    /// Forgets a finished transfer. One whose job has not ended yet (`TransferRecord.task`) is
    /// kept until it has.
    public func remove(_ id: TransferID) {
        guard let t = transferTable[id], !t.isBusy else { return }
        transferTable[id] = nil
        emit(.transferRemoved(id))
    }

    /// Forgets every transfer that is no longer active (and whose job has ended).
    public func clearFinished() {
        for (id, t) in transferTable where !t.isBusy {
            transferTable[id] = nil
            emit(.transferRemoved(id))
        }
    }

    // MARK: Text

    public func sendText(_ text: String, to peer: ConnectID) async throws {
        guard !termination.isTerminated else { throw WarpError.notRunning }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WarpError.nothingToSend }
        guard let p = peerTable[peer] else { throw WarpError.unknownPeer }
        guard p.snapshot.state == .online, let link = p.link else { throw WarpError.peerNotOnline }
        var note = WireNote()
        note.ident = connectID.rawValue
        note.sentAt = nextOpKey()
        note.text = text
        do {
            _ = try await link.warp.sendTextMessage(note, options: .timeout(.seconds(10)))
        } catch {
            throw WarpError.rpcFailed(describe(error))
        }
        let n = TextNote(id: UUID(), peer: peer, direction: .outgoing, text: text, date: Date())
        keepNote(n)
        emit(.text(n))
    }

    /// Keeps `n` in `notes`, forgetting the oldest beyond `maxNotesKept` notes or
    /// `maxNoteBytesKept` bytes of text (the newest note is always kept). Only connected peers
    /// may leave notes (`textReceived`), but a connected peer's ident is public (it is its DNS-SD
    /// name) and the TLS port authenticates no caller, so anyone on the network can send notes
    /// under it: what is kept must stay bounded however many arrive.
    func keepNote(_ n: TextNote) {
        notes.append(n)
        var bytes = notes.reduce(0) { $0 + $1.text.utf8.count }
        var drop = 0
        while drop < notes.count - 1, notes.count - drop > Self.maxNotesKept || bytes > Self.maxNoteBytesKept {
            bytes -= notes[drop].text.utf8.count
            drop += 1
        }
        notes.removeFirst(drop)
    }

    // MARK: Bulk failure

    func failWaitingTransfers(with peer: ConnectID) {
        for t in transferTable.values where t.snapshot.id.peer == peer {
            if t.snapshot.state == .waitingForPermission || t.snapshot.state == .calculating {
                setTransferState(t, .failed("Connection lost"))
            }
        }
    }

    /// Sends whose every piece is written are left to their delivery (`WarpSession.stop`).
    func failActiveTransfers(reason: String) {
        for t in transferTable.values where t.snapshot.state.isActive
            && !(t.snapshot.state == .transferring && t.delivery != nil) {
            t.stop.set()
            t.task?.cancel()
            setTransferState(t, .failed(termination.isTerminated ? Self.aborted : reason))
        }
    }

    /// What a session that takes nothing answers an offer or a note with
    /// (`WarpConfiguration.acceptsIncoming`), as UNAVAILABLE.
    public static let notReceiving = "not receiving"
    /// What a pull refused by its `mayStart` is answered with, as UNAVAILABLE.
    public static let offerWithdrawn = "offer withdrawn"

    static let maxTopLevelNames = 100_000
    static let maxItemsPerOffer: UInt64 = 10_000_000
    /// Incoming records kept, per peer and for all peers, and what their names take in memory
    /// (`nameCost`): per offer, per peer and for all peers (`makeRoomForOffer`). 50,000 photos
    /// selected at once ("IMG_20240101_120000.HEIC") take 4 MB. A request is limited to 4 MiB,
    /// which with `maxTopLevelNames` names keeps one offer's names below 11 MB.
    static let maxOffersPerPeer = 64
    static let maxIncomingRecords = 256
    static let maxNameBytesPerOffer = 12 << 20
    static let maxNameBytesPerPeer = 32 << 20
    static let maxNameBytesKept = 64 << 20
    /// Text notes kept, by count and by bytes of text (`keepNote`).
    static let maxNotesKept = 1000
    static let maxNoteBytesKept = 16 << 20

    nonisolated static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? RPCError, e.code == .cancelled { return true }
        return false
    }
}
