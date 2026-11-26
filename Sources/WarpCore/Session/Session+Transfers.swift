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

/// Live state for one transfer. Confined to the session actor.
final class TransferRecord {
    var snapshot: TransferSnapshot
    var urls: [URL] = []
    var plan: OutgoingPlan?
    var offer: WireOffer?
    var task: Task<Void, Never>?
    var stop = StopFlag()
    var transferStarted: Date?
    var lastEmit = Date.distantPast

    init(_ snapshot: TransferSnapshot) { self.snapshot = snapshot }
}

/// What the StartTransfer handler needs to stream an outgoing transfer.
struct SendJob: Sendable {
    let id: TransferID
    let plan: OutgoingPlan
    let blockSize: Int
    let compress: Bool
    let stop: StopFlag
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
        t.snapshot.state = state
        if !state.isActive { t.snapshot.bytesPerSecond = 0 }
        emitTransfer(t)
    }

    // MARK: Sending

    /// Offers files and folders to a connected peer. Returns once the offer is delivered;
    /// the data flows when the peer accepts.
    @discardableResult
    public func send(_ urls: [URL], to peer: ConnectID) async throws -> TransferID {
        guard case .running = status else { throw WarpError.notRunning }
        guard let p = peerTable[peer] else { throw WarpError.unknownPeer }
        guard p.snapshot.state == .online, p.link != nil else { throw WarpError.peerNotOnline }
        guard !urls.isEmpty else { throw WarpError.nothingToSend }

        let id = TransferID(peer: peer, key: nextOpKey())
        let names = urls.map(\.lastPathComponent)
        let t = TransferRecord(TransferSnapshot(
            id: id, direction: .outgoing, peerName: p.snapshot.title,
            title: names.count == 1 ? names[0] : "\(names.count) items", mimeType: "application/octet-stream",
            topLevelNames: names, itemCount: UInt64(names.count), totalBytes: 0, bytesTransferred: 0,
            state: .calculating, startedAt: Date(), wouldOverwrite: false, insufficientSpace: false,
            savedItems: [], bytesPerSecond: 0))
        t.urls = urls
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
        guard peerTable[id.peer]?.snapshot.state == .online else { throw WarpError.peerNotOnline }
        t.snapshot.bytesTransferred = 0
        t.transferStarted = nil
        t.stop = StopFlag()
        setTransferState(t, .calculating)
        try await prepareAndOffer(t)
    }

    private func prepareAndOffer(_ t: TransferRecord) async throws {
        let urls = t.urls
        let plan: OutgoingPlan
        do {
            plan = try await Task.detached { try OutgoingPlan.build(urls: urls) }.value
        } catch {
            let message = switch error as? OutgoingPlan.BuildError {
            case .notFound(let p): "Not found: \(p)"
            case .unreadable(let p, let e): "Cannot read \(p): \(String(cString: strerror(e)))"
            case .empty: "Nothing to send"
            case nil: describe(error)
            }
            setTransferState(t, .failed(message))
            throw WarpError.fileError(message)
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
        var offer = WireOffer()
        offer.op = opRef(t.snapshot.id.key, zlib: configuration.preferCompression)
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
    }

    /// StartTransfer arrived: the peer accepted one of our offers.
    func beginSending(_ ref: WireOpRef) throws -> SendJob {
        let id = TransferID(peer: ConnectID(rawValue: ref.ident), key: ref.opKey)
        guard let t = transferTable[id], t.snapshot.direction == .outgoing, let plan = t.plan,
              t.snapshot.state == .waitingForPermission else {
            throw RPCError(code: .notFound, message: "no such pending transfer")
        }
        t.stop = StopFlag()
        t.transferStarted = Date()
        t.snapshot.bytesTransferred = 0
        setTransferState(t, .transferring)
        return SendJob(id: id, plan: plan, blockSize: configuration.blockSize,
                       compress: ref.zlib && configuration.preferCompression, stop: t.stop)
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
            if Self.isCancellation(error) {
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

    // MARK: Receiving

    /// ProcessTransferOpRequest: a peer offers us something.
    func offerReceived(_ offer: WireOffer) throws {
        let peer = ConnectID(rawValue: offer.op.ident)
        guard let p = peerTable[peer] else {
            throw RPCError(code: .notFound, message: "unknown sender")
        }
        let id = TransferID(peer: peer, key: offer.op.opKey)
        if let existing = transferTable[id] {
            // Same key again: the sender is retrying.
            guard existing.snapshot.direction == .incoming, existing.snapshot.state != .transferring else { return }
            existing.offer = offer
            existing.stop = StopFlag()
            existing.snapshot.bytesTransferred = 0
            refreshChecks(existing)
            setTransferState(existing, .waitingForPermission)
            maybeAutoAccept(existing)
            return
        }

        let waiting = transferTable.values.filter {
            $0.snapshot.id.peer == peer && $0.snapshot.direction == .incoming && $0.snapshot.state == .waitingForPermission
        }.count
        guard waiting < 64 else {
            throw RPCError(code: .resourceExhausted, message: "too many pending offers")
        }
        let names = offer.topLevelNames
        let t = TransferRecord(TransferSnapshot(
            id: id, direction: .incoming, peerName: offer.senderDisplayName.isEmpty ? p.snapshot.title : offer.senderDisplayName,
            title: offer.singleItemName.isEmpty ? names.joined(separator: ", ") : offer.singleItemName,
            mimeType: offer.singleItemMime, topLevelNames: names, itemCount: offer.itemTotal,
            totalBytes: offer.byteTotal, bytesTransferred: 0, state: .waitingForPermission, startedAt: Date(),
            wouldOverwrite: false, insufficientSpace: false, savedItems: [], bytesPerSecond: 0))
        t.offer = offer
        transferTable[id] = t

        guard !names.isEmpty, names.count <= Self.maxTopLevelNames, names.allSatisfy(PathRules.isValidComponent),
              offer.itemTotal > 0, offer.itemTotal <= Self.maxItemsPerOffer else {
            setTransferState(t, .failed("The offer contains unsafe file names"))
            log("Refused an offer from \(p.snapshot.title) with unsafe names: \(names)")
            let ref = opRef(id.key)
            if let link = p.link {
                Task { _ = try? await link.warp.cancelTransferOpRequest(ref, options: .timeout(.seconds(10))) }
            }
            return
        }
        refreshChecks(t)
        emitTransfer(t)
        log("\(t.snapshot.peerName) offers \(t.snapshot.title) (\(offer.itemTotal) items, \(offer.byteTotal) bytes)")
        maybeAutoAccept(t)
    }

    private func refreshChecks(_ t: TransferRecord) {
        let dir = configuration.downloadDirectory
        if let free = FreeSpace.available(at: dir) {
            t.snapshot.insufficientSpace = free < t.snapshot.totalBytes &+ configuration.minimumFreeSpace
        }
        t.snapshot.wouldOverwrite = t.snapshot.topLevelNames.contains {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    private func maybeAutoAccept(_ t: TransferRecord) {
        guard configuration.autoAccept, !groupKey.isInsecureDefault, !t.snapshot.insufficientSpace,
              !t.snapshot.wouldOverwrite || !configuration.overwriteExisting else { return }
        let id = t.snapshot.id
        Task { await self.accept(id) }
    }

    /// Accepts an incoming offer and starts pulling the data.
    public func accept(_ id: TransferID) async {
        guard let t = transferTable[id], t.snapshot.direction == .incoming,
              t.snapshot.state == .waitingForPermission, let offer = t.offer else { return }
        guard let p = peerTable[id.peer], p.snapshot.state == .online, let link = p.link else {
            setTransferState(t, .failed("Not connected"))
            return
        }
        let agreed = offer.op.zlib && configuration.preferCompression
        let ref = opRef(id.key, zlib: agreed)
        let job = ReceiveJob(id: id, link: link, ref: ref, destination: configuration.downloadDirectory,
                             names: offer.topLevelNames, count: offer.itemTotal, bytes: offer.byteTotal,
                             decompress: agreed, overwrite: configuration.overwriteExisting, stop: t.stop)
        t.transferStarted = Date()
        setTransferState(t, .transferring)
        t.task = Task { [weak self] in await self?.runReceive(job) }
    }

    /// Declines an incoming offer.
    public func decline(_ id: TransferID) async {
        guard let t = transferTable[id], t.snapshot.direction == .incoming,
              t.snapshot.state == .waitingForPermission else { return }
        setTransferState(t, .cancelledByReceiver)
        let ref = opRef(id.key)
        if let link = peerTable[id.peer]?.link {
            _ = try? await link.warp.cancelTransferOpRequest(ref, options: .timeout(.seconds(10)))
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
        let stop: StopFlag
    }

    nonisolated func runReceive(_ job: ReceiveJob) async {
        do {
            let outcome = try await job.link.warp.startTransfer(job.ref) { response in
                let writer = try IncomingWriter(destination: job.destination, opKey: job.id.key,
                                                topLevelNames: job.names, expectedCount: job.count,
                                                offeredBytes: job.bytes, decompress: job.decompress,
                                                overwrite: job.overwrite)
                do {
                    var lastReport = ContinuousClock.now
                    for try await piece in response.messages {
                        if job.stop.isSet { throw CancellationError() }
                        try writer.receive(piece)
                        if ContinuousClock.now - lastReport > .milliseconds(250) {
                            lastReport = .now
                            await self.receiveProgress(job.id, bytes: writer.bytesWritten)
                        }
                    }
                    await self.receiveProgress(job.id, bytes: writer.bytesWritten)
                    // Deployed senders end the stream normally when their user stops a
                    // transfer, and send StopTransfer alongside. Give that a moment to land
                    // before committing what might be a cut-off file.
                    try await Task.sleep(for: .milliseconds(500))
                    if job.stop.isSet { throw CancellationError() }
                    return try writer.finish()
                } catch {
                    writer.abort()
                    throw error
                }
            }
            await receiveFinished(job.id, outcome)
        } catch let rejection as IncomingWriter.Rejection {
            await receiveFailed(job.id, "Rejected incoming data: \(rejection)", tellPeer: true)
        } catch {
            if job.stop.isSet { return }
            await receiveFailed(job.id, describe(error), tellPeer: !Self.isCancellation(error))
        }
    }

    func receiveProgress(_ id: TransferID, bytes: UInt64) {
        guard let t = transferTable[id], t.snapshot.state == .transferring else { return }
        t.snapshot.bytesTransferred = bytes
        emitTransfer(t, force: false)
    }

    func receiveFinished(_ id: TransferID, _ outcome: IncomingWriter.Outcome) {
        guard let t = transferTable[id] else { return }
        t.task = nil
        t.snapshot.savedItems = outcome.savedItems
        if outcome.warnings.isEmpty {
            setTransferState(t, .finished)
        } else {
            setTransferState(t, .finishedWithWarning(outcome.warnings.joined(separator: " ")))
        }
        log("Received \(t.snapshot.title) from \(t.snapshot.peerName)")
    }

    func receiveFailed(_ id: TransferID, _ reason: String, tellPeer: Bool) async {
        guard let t = transferTable[id] else { return }
        t.task = nil
        guard t.snapshot.state == .transferring else { return }
        setTransferState(t, .failed(reason))
        log("Receiving \(t.snapshot.title) failed: \(reason)")
        if tellPeer, let link = peerTable[id.peer]?.link {
            var halt = WireHalt()
            halt.op = opRef(id.key)
            halt.failed = true
            _ = try? await link.warp.stopTransfer(halt, options: .timeout(.seconds(10)))
        }
    }

    // MARK: Cancelling and stopping

    /// Withdraws an outgoing offer, declines an incoming one, or stops a running transfer.
    public func cancel(_ id: TransferID) async {
        guard let t = transferTable[id] else { return }
        let link = peerTable[id.peer]?.link
        switch (t.snapshot.direction, t.snapshot.state) {
        case (.incoming, .waitingForPermission):
            await decline(id)
        case (.outgoing, .waitingForPermission), (.outgoing, .calculating):
            setTransferState(t, .cancelledBySender)
            let ref = opRef(id.key)
            _ = try? await link?.warp.cancelTransferOpRequest(ref, options: .timeout(.seconds(10)))
        case (.outgoing, .transferring):
            t.stop.set()
            setTransferState(t, .stoppedBySender)
            await sendStop(id, link: link)
        case (.incoming, .transferring):
            t.stop.set()
            t.task?.cancel()
            setTransferState(t, .stoppedByReceiver)
            await sendStop(id, link: link)
        default:
            return
        }
    }

    private func sendStop(_ id: TransferID, link: PeerLink?) async {
        var halt = WireHalt()
        halt.op = opRef(id.key)
        halt.failed = false
        _ = try? await link?.warp.stopTransfer(halt, options: .timeout(.seconds(10)))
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
        if halt.failed {
            setTransferState(t, .failed("The other device reported an error"))
        } else {
            setTransferState(t, t.snapshot.direction == .outgoing ? .stoppedByReceiver : .stoppedBySender)
        }
    }

    /// Forgets a finished transfer.
    public func remove(_ id: TransferID) {
        guard let t = transferTable[id], !t.snapshot.state.isActive else { return }
        transferTable[id] = nil
        emit(.transferRemoved(id))
    }

    /// Forgets every transfer that is no longer active.
    public func clearFinished() {
        for (id, t) in transferTable where !t.snapshot.state.isActive {
            transferTable[id] = nil
            emit(.transferRemoved(id))
        }
    }

    // MARK: Text

    public func sendText(_ text: String, to peer: ConnectID) async throws {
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
        notes.append(n)
        emit(.text(n))
    }

    // MARK: Bulk failure

    func failWaitingTransfers(with peer: ConnectID) {
        for t in transferTable.values where t.snapshot.id.peer == peer {
            if t.snapshot.state == .waitingForPermission || t.snapshot.state == .calculating {
                setTransferState(t, .failed("Connection lost"))
            }
        }
    }

    func failActiveTransfers(reason: String) {
        for t in transferTable.values where t.snapshot.state.isActive {
            t.stop.set()
            t.task?.cancel()
            setTransferState(t, .failed(reason))
        }
    }

    static let maxTopLevelNames = 100_000
    static let maxItemsPerOffer: UInt64 = 10_000_000

    nonisolated static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? RPCError, e.code == .cancelled { return true }
        return false
    }
}
