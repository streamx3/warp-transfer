// SPDX-License-Identifier: MPL-2.0

import Foundation
import Observation
import OutboxKit
import os
import UIKit
import UniformTypeIdentifiers
import WarpCore

/// Sends what the share extension queued (vault ch.18 §18.10).
///
/// The extension writes each share as a job into the App Group outbox's ready/ folder and posts
/// `OutboxSignal`; this sends the job with the app's session. (A text or a link the extension
/// may send itself, as this app; it then records it in `SentNotesJournal` instead, and this adds
/// it to the device's messages.)
/// What goes out depends on `AppModel.backgroundPhase`:
/// - in front: any job whose device is online;
/// - in the grace period: texts only, one short call. A file job gets a "Ready to send"
///   notification instead, because suspension would kill its offer before anyone accepts it;
/// - suspended, or back in front before the queued suspend has run: nothing.
///
/// A job is claimed by renaming ready/<job> to sending/<job>. It stays in sending/ while this
/// process holds its transfer, because Retry reads the files from there, and goes back to ready/
/// when that record is removed. Drains and taps run one at a time, in `chain`.
///
/// A share of files the sheet sends itself waits in sheet/ meanwhile (§18.10 step 2). It shows
/// here read-only, and if the sheet dies, this takes it over into ready/ (`sweepSheet`), where
/// it goes on as any other share. What the sheet delivered it records in `SentFilesJournal`.
///
/// An offer still waiting for Accept when the app leaves the network is withdrawn, and its key
/// is never offered again (decision 10, `networkSuspended`): the device gets a new row with a
/// fresh prompt, where a same-key re-offer would revive the old one without telling anyone.
///
/// It also writes peers.json, presence.json and identity.json, which the sheet reads.
@Observable
@MainActor
final class OutboxCoordinator {
    /// A committed job and the folder it is in.
    struct Entry: Equatable, Identifiable {
        var job: OutboxJob
        var folder: Outbox.Folder
        var id: UUID { job.id }
    }

    /// Jobs in ready/ and sending/, oldest first, without finished or declined ones.
    private(set) var entries: [Entry] = []
    /// Jobs the share sheet holds in sheet/ while it sends them itself, oldest first, without
    /// finished or declined ones and without any listed in `entries`. Shown read-only.
    private(set) var sheetJobs: [OutboxJob] = []
    /// The sheet's lease while it is live and one of `sheetJobs` is listed: its stage and
    /// progress, for that job's card.
    private(set) var sheetLease: SheetLease?
    /// Devices that came online since the session last started. Not `AppModel.peers`: a stopped
    /// session leaves each peer's last state in place, online included.
    private(set) var onlinePeers: Set<ConnectID> = []
    /// Jobs being claimed or offered, or waiting their turn after a tap.
    private(set) var busy: Set<UUID> = []
    /// Each job's transfer in this process.
    private(set) var transferOf: [UUID: TransferID] = [:]
    /// Shown under the shares until dismissed.
    private(set) var interruptedNotice: String?
    /// Jobs whose "Ready to send" notification was tapped. That tap is the user's: the job goes
    /// out as a tap, past the 24 h and attempt limits, once its device is online.
    private var tapped: Set<UUID> = []
    /// "Send from Warp Transfer" opened the app for this job before the sheet committed it:
    /// opened once it arrives (`signalled`).
    private var openOnArrival: UUID?
    /// The gate of each job's latest offer: its `mayStart`, which `networkSuspended` shuts. None
    /// opens from then until the suspend has run (`networkLeft`).
    @ObservationIgnored private var gates = OfferGates()

    @ObservationIgnored private weak var model: AppModel?
    private let store: Outbox?
    private let root: URL?
    /// Op keys are uptime microseconds, so a stored key is reused only within its boot.
    private let boot = currentBootID()
    @ObservationIgnored private var observer: OutboxSignalObserver?
    @ObservationIgnored private var chain: Task<Void, Never>?
    @ObservationIgnored private var drainQueued = false
    @ObservationIgnored private var jobOf: [TransferID: UUID] = [:]
    /// The last transfer state written for each job, so progress events write nothing.
    @ObservationIgnored private var applied: [UUID: TransferState] = [:]
    /// Jobs listed while the app was in front. Their cards were on screen, so leaving the app
    /// posts no notification for them.
    @ObservationIgnored private var seenInFront: Set<UUID> = []
    /// Jobs this process posted a notification for, or tried to.
    @ObservationIgnored private var noticed: Set<UUID> = []
    @ObservationIgnored private var reportedUnreadable: Set<String> = []
    /// What peers.json holds, by ConnectID string, and the strangers seen this run.
    @ObservationIgnored private var book = PeerBook()
    @ObservationIgnored private var directorySave: Task<Void, Never>?
    @ObservationIgnored private var leaseRefresh: Task<Void, Never>?
    /// What this process has seen of the Local Network permission: allowed once a device came
    /// online, denied when the session reported it. The sheet dials only when it is allowed.
    @ObservationIgnored private var localNetwork = AppIdentity.LocalNetwork.unknown
    /// The identity.json content last written or read, so an unchanged one is not written again.
    @ObservationIgnored private var publishedIdentity: AppIdentity?
    /// Notes the sheet sent that are in `AppModel.notes` already. Their files may outlive the
    /// import if a delete fails; this keeps them from being added twice in one run.
    @ObservationIgnored private var importedNotes: Set<UUID> = []
    /// Shares of files the sheet delivered by itself; nil without the App Group.
    @ObservationIgnored private let sentFiles: SentFilesJournal?
    /// Job folders in sheet/ at the last listing, readable or not.
    @ObservationIgnored private var sheetFolders = 0
    /// When sheet/ is swept again; nil while nothing there needs it.
    @ObservationIgnored private var nextSheetSweep: ContinuousClock.Instant?
    /// Runs the sweeps of `nextSheetSweep`, and reads the lease for the cards every second
    /// meanwhile.
    @ObservationIgnored private var sheetWatch: Task<Void, Never>?

    static let interruptedText = "A share was interrupted; share it again."
    /// Why a share's offer ended when the app left the network (decision 10).
    static let withdrawnText = "Withdrawn when \(Platform.appName) went to the background."
    /// How long withdrawing an offer waits for its device to hear of it: as long as the share
    /// sheet's (287 ms seen live against upstream, vault §18.10).
    nonisolated static let withdrawRPC = DirectFileLimits.cancelRPC
    private static let log = Logger(subsystem: "com.streamx3.warptransfer.ios", category: "outbox")

    /// Opens the outbox and sweeps what the last run left. Runs before launch finishes, so
    /// before anything can claim a job.
    init(model: AppModel) {
        self.model = model
        var opened: (Outbox, URL)?
        do {
            let root = try AppGroup.root()
            opened = (try Outbox(root: root), root)
        } catch {
            Self.log.error("outbox unavailable: \(String(describing: error), privacy: .public)")
        }
        store = opened?.0
        root = opened?.1
        var journal: SentFilesJournal?
        if let root = opened?.1 {
            do {
                journal = try SentFilesJournal(root: root)
            } catch {
                Self.log.error("sent files unavailable: \(String(describing: error), privacy: .public)")
            }
        }
        sentFiles = journal
        guard let store, let root else { return }
        let report = store.sweepAtLaunch()
        Self.log.notice("""
            sweep: \(report.requeued.count) requeued, \(report.discarded.count) discarded, \
            \(report.interrupted) interrupted
            """)
        if report.interrupted > 0 { interruptedNotice = Self.interruptedText }
        // A new process has no connections yet, whatever the last one wrote.
        var stale = false
        // What the sheet sent or queued while the app did not run counts before anything expires
        // (`PeerDirectory.pendingUses`): only the app writes `lastUsedAt`, and it imports those
        // records only below. A use taken from them is saved before they go (`importSentNotes`).
        let uses = PeerDirectory.pendingUses(outbox: store)
        var loaded = PeerDirectory(root: root).load(pendingUses: uses)
        for i in loaded.indices {
            if let used = uses[loaded[i].id], loaded[i].lastUsedAt == used { stale = true }
            // No connection yet; an older build's entry gets its 30 days (`PeerDirectory.expiry`)
            // from now, and `isUserAdded` once from `isManual`, which no snapshot can undo then.
            if loaded[i].settleAtLaunch(now: .now) { stale = true }
        }
        book = PeerBook(loaded)
        if stale { scheduleDirectorySave() }
        reload()
        publishedIdentity = IdentityFile(root: root).read()
        localNetwork = publishedIdentity?.localNetwork ?? .unknown
        publishIdentity()
        importSentNotes(sweeping: true)
        sentFiles?.sweep()
        // A sheet that died while the app was not running left its job in sheet/.
        sweepSheet()
    }

    /// Drains whenever the extension commits a job. A suspended app gets the signal when it
    /// resumes, and a killed one never does, so launch and every foreground drain as well.
    func startObserving() {
        guard store != nil, observer == nil else { return }
        do {
            observer = try OutboxSignalObserver(queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.signalled() }
            }
        } catch {
            Self.log.error("\(error.description, privacy: .public)")
        }
    }

    /// The sheet committed a job, sent a message itself, or ended a share of files it sent itself
    /// (delivered, handed off, or left behind).
    private func signalled() {
        importSentNotes()
        sweepSheet()
        if isInFront {
            // Renewed now: the sheet takes a lease not renewed since its commit for an app that
            // died in front (its lease says foreground for up to a minute) and posts its own
            // notification.
            writePresence(.foreground())
            listNow()
        }
        if let id = openOnArrival {
            reload()
            if entries.contains(where: { $0.id == id }) {
                openOnArrival = nil
                return open(id)   // drains
            }
        }
        drain()
    }

    /// The share sheet's "Send from Warp Transfer": warptransfer://share?job=<id>. The job is
    /// sent as a tap and shown, as for its notification (`open`); the sheet commits it a moment
    /// after opening the app, so one not yet listed is opened when it arrives. Other URLs are
    /// ignored.
    func openFromSheet(_ url: URL) {
        guard url.scheme == "warptransfer", url.host() == "share",
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                  .queryItems?.first(where: { $0.name == "job" })?.value,
              let id = UUID(uuidString: value) else {
            Self.log.notice("open URL ignored: \(url.absoluteString, privacy: .public)")
            return
        }
        reload()
        if entries.contains(where: { $0.id == id }) {
            openOnArrival = nil
            open(id)
        } else {
            openOnArrival = id
            drain()
        }
    }

    /// Lists the jobs now, not when the drain gets to them: a drain may wait up to 15 s on each
    /// offer to a device that does not answer, and the sheet has said "Waiting in Warp Transfer".
    private func listNow() {
        reload()
        if isInFront { seenInFront.formUnion(entries.map(\.id)) }
    }

    // MARK: App phases

    /// The scene started the session. A launch in the background (to answer a notification)
    /// is not in front, so it holds no lease.
    func appStarted() {
        guard store != nil, UIApplication.shared.applicationState != .background else { return }
        holdLease()
    }

    func appEnteredForeground() {
        guard let store else { return }
        holdLease()
        // On an iPad the sheet can be interrupted while the app runs.
        if store.removeAbandonedStaging() > 0 { interruptedNotice = Self.interruptedText }
        importSentNotes()
        sweepSheet()
        listNow()
        drain()
    }

    /// The sheet may hand a job over until the grace period ends.
    func appEnteredBackground(graceEnds: Date) {
        guard store != nil else { return }
        stopLease()
        writePresence(.grace(until: graceEnds))
    }

    /// Written at once: the process may be frozen before any later write.
    ///
    /// Withdraws every share's offer that no pull has reached (decision 10, `withdrawOffers`) and
    /// returns the transfers whose devices must be told: `AppModel` cancels them before the
    /// session suspends. Whether that call goes out or not, their keys are cleared already.
    /// Nothing is offered from now until that suspend has run (`networkLeft`).
    func networkSuspended() -> [TransferID] {
        guard store != nil else { return [] }
        stopLease()
        writePresence(.suspended())
        let withdrawals = withdrawOffers()
        wentOffline(onlinePeers)
        saveDirectoryNow()
        return withdrawals
    }

    /// The suspend queued after `networkSuspended` has run. Until then the session was still on
    /// the network, even with the app back in front, and an offer made meanwhile would have been
    /// cut off by the suspend without being withdrawn, then offered again under its key after the
    /// resume. The next offer goes once the session runs again (its status drains).
    func networkLeft() {
        guard store != nil else { return }
        gates.left()
    }

    /// Shuts each offer's gate, so no pull starts from now on, and records the outcome in job.json
    /// before the process may be frozen. A pull that started first wins: the job records
    /// `reachedTransfer` and waits for a tap, as today. Otherwise its key is cleared
    /// (`ReofferPolicy.afterWithdrawal`), and the next offer goes under a new one.
    ///
    /// Returns the records still offered, which the caller cancels so the device's row reads
    /// "cancelled by sender"; their events settle them in `apply`. A record that has ended
    /// already (the offer failed, or the connection was lost, in this stay in front) is released
    /// now: it could never be pulled again, and its job goes back to ready/. An offer still on its
    /// way is settled by `sendFiles` once the call returns.
    private func withdrawOffers() -> [TransferID] {
        var cancels: [TransferID] = []
        for (id, found) in gates.leave() {
            let pulled = found == .pulled
            guard let entry = locate(id) else {
                gates.forget(id)
                continue
            }
            let settled = ReofferPolicy.afterWithdrawal(of: entry.job, pullStarted: pulled)
            if settled != entry.job { write(settled, in: entry.folder) }
            guard !pulled, let tid = transferOf[id], let transfer = model?.transfers[tid] else { continue }
            if transfer.state.isActive {
                cancels.append(tid)
            } else {
                settleWithdrawn(id, settled, reason: nil)
            }
        }
        return cancels
    }

    /// A withdrawn offer's record has ended: the job forgets its key and the record, and goes back
    /// to ready/ for an offer under a new key. Without the record there is no Retry under the
    /// old key either.
    private func settleWithdrawn(_ id: UUID, _ job: OutboxJob, reason: String?) {
        var job = job
        job.offer = nil
        job.lastKnownState = .failed
        if let reason { job.lastError = reason }
        write(job, in: .sending)
        if let tid = transferOf[id], let model {
            unmap(tid)
            Task { await model.forgetQueuedRecord(tid) }
        }
        requeue(id)
    }

    private func holdLease() {
        writePresence(.foreground())
        guard leaseRefresh == nil else { return }
        leaseRefresh = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Presence.refreshInterval))
                guard !Task.isCancelled, let self else { return }
                if self.model?.backgroundPhase == .foreground { self.writePresence(.foreground()) }
            }
        }
    }

    private func stopLease() {
        leaseRefresh?.cancel()
        leaseRefresh = nil
    }

    private func writePresence(_ presence: Presence) {
        guard let root else { return }
        do {
            try PresenceFile(root: root).write(presence)
        } catch {
            Self.log.error("presence: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Session events

    /// Every session event, before `AppModel` folds it in.
    func handle(_ event: WarpEvent) {
        guard store != nil else { return }
        switch event {
        case .status(let status):
            if case .running = status {
                drain()
            } else {
                wentOffline(onlinePeers)
            }
            if status == .localNetworkDenied { setLocalNetwork(.denied) }
        case .peer(let peer):
            record(peer)
            if peer.state == .online {
                // A device answered, so this app may use the network, and so may its sheet.
                setLocalNetwork(.allowed)
                if onlinePeers.insert(peer.id).inserted { drain() }
            } else if onlinePeers.contains(peer.id) {
                wentOffline([peer.id])
            }
        case .peerRemoved(let id):
            // Kept in peers.json: it lists devices known, not devices present.
            if onlinePeers.contains(id) { wentOffline([id]) }
        case .transfer(let transfer):
            if let id = jobOf[transfer.id] { apply(transfer, to: id) }
        case .transferRemoved(let tid):
            released(tid)
        case .text, .log:
            break
        }
    }

    /// Follows a job's transfer into its job.json.
    private func apply(_ transfer: TransferSnapshot, to id: UUID) {
        guard let store, applied[id] != transfer.state,
              var job = try? store.readJob(id, in: .sending) else { return }
        applied[id] = transfer.state
        switch transfer.state {
        case .calculating:
            return
        case .waitingForPermission:
            job.lastKnownState = .waiting
            job.lastError = nil   // offered again
        case .transferring:
            job.lastKnownState = .transferring
            job.reachedTransfer = true
        case .finished, .finishedWithWarning:
            // Marked first, so a job whose deletion is cut short is never sent again.
            job.lastKnownState = .finished
            write(job, in: .sending)
            finish(id)
            return
        case .cancelledByReceiver:
            job.lastKnownState = .declined
            write(job, in: .sending)
            finish(id)
            return
        case .cancelledBySender:
            // The app withdrew it as it left the network, or refused a pull after that: it goes
            // out again under a new key (decision 10).
            if gates[id]?.isWithdrawn == true {
                settleWithdrawn(id, job, reason: Self.withdrawnText)
                return
            }
            // The user cancelled it in the app.
            finish(id)
            return
        case .failed(let reason):
            // Withdrawn, then failed before the cancel reached it (the suspend, a lost connection).
            if gates[id]?.isWithdrawn == true {
                settleWithdrawn(id, job, reason: Self.withdrawnText)
                return
            }
            job.lastKnownState = .failed
            job.lastError = reason
        case .stoppedBySender:
            job.lastKnownState = .stopped
            job.lastError = "Stopped"
        case .stoppedByReceiver:
            job.lastKnownState = .stopped
            job.lastError = "Stopped by \(transfer.peerName)"
        }
        // Failed and stopped jobs stay in sending/: Retry reads the files from there.
        write(job, in: .sending)
        reload()
    }

    /// The job is done with: its folder goes, and so does its notification.
    private func finish(_ id: UUID) {
        if let tid = transferOf[id] { unmap(tid) }
        tapped.remove(id)
        gates.forget(id)
        do {
            try store?.remove(id, from: .sending)
        } catch {
            Self.log.error("remove \(id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        model?.notifier.withdrawOutboxReady(id)
        reload()
    }

    /// The record that Retry used is gone, so a failed or stopped job goes back to the queue.
    private func released(_ tid: TransferID) {
        guard let id = jobOf[tid] else { return }
        unmap(tid)
        requeue(id)
    }

    private func map(_ tid: TransferID, to id: UUID) {
        transferOf[id] = tid
        jobOf[tid] = id
        applied[id] = nil
    }

    private func unmap(_ tid: TransferID) {
        guard let id = jobOf.removeValue(forKey: tid) else { return }
        transferOf[id] = nil
        applied[id] = nil
    }

    // MARK: Draining

    /// Sends what can go now. Idempotent, and never runs twice at once: calls made while a
    /// drain waits to start add nothing.
    func drain() {
        guard store != nil, !drainQueued else { return }
        drainQueued = true
        enqueue { [weak self] in
            guard let self else { return }
            // Cleared first, so a signal during this pass queues one more.
            self.drainQueued = false
            await self.drainOnce()
        }
    }

    private func enqueue(_ work: @escaping @MainActor @Sendable () async -> Void) {
        let previous = chain
        chain = Task {
            await previous?.value
            await work()
        }
    }

    private func drainOnce() async {
        guard let model, model.backgroundPhase != .suspended else { return }
        reload()
        if isInFront { seenInFront.formUnion(entries.map(\.id)) }
        for id in entries.map(\.id) {
            guard let model = self.model, model.backgroundPhase != .suspended else { break }
            await act(on: id, trigger: tapped.contains(id) ? .userTap : .automatic)
            if model.backgroundPhase == .grace { await noticeIfWaiting(id) }
        }
        reload()
    }

    /// Files are offered only in front. `backgroundPhase` alone says foreground during a launch
    /// in the background, before any scene phase change.
    private var isInFront: Bool {
        model?.backgroundPhase == .foreground && UIApplication.shared.applicationState != .background
    }

    /// Sends the job if its device is online and the re-offer rules allow it.
    private func act(on id: UUID, trigger: ReofferTrigger) async {
        // Its device is being chosen (`picker`): nothing goes to the old one meanwhile.
        guard picker?.id != id else { return }
        guard let model, var entry = locate(id), let target = entry.job.target else { return }
        let peer = ConnectID(rawValue: target.peer)
        // A device that is not online leaves the job as it is.
        guard onlinePeers.contains(peer), let snapshot = model.peers[peer] else { return }
        let goesAsText = if case .text(let text) = entry.job.payload {
            !SharedText.sendsAsFile(text, acceptsText: snapshot.acceptsText)
        } else {
            false
        }
        // A text is one call with a 10 s deadline, so it may go from the grace period.
        guard isInFront || (goesAsText && model.backgroundPhase == .grace) else { return }
        // A removed record whose event has not arrived yet: wait for it to requeue the job.
        if let tid = transferOf[id], model.transfers[tid] == nil { return }
        // Back in front with a suspend still queued (`networkLeft`): what goes out now would be
        // cut off by it, offer or retry alike. A tap waits for the resume, as a notification's does.
        guard !gates.isLeaving else {
            if trigger == .userTap { tapped.insert(id) }
            return
        }
        // The device is online and the job may go now: a tap on its notification is used up.
        if trigger == .userTap { tapped.remove(id) }
        // A withdrawn offer's key is never used again, even if job.json could not be written.
        if gates[id]?.isWithdrawn == true { entry.job.offer = nil }
        let decision = ReofferPolicy.decide(job: entry.job, currentBoot: boot, heldTransfer: heldTransfer(for: id),
                                            now: .now, trigger: trigger)
        switch decision {
        case .never, .inProgress, .waitForTap:
            return
        case .retryExisting:
            guard entry.folder == .sending, let tid = transferOf[id] else { return }
            await retry(entry.job, as: tid, decision: decision, trigger: trigger)
        case .offer(let key):
            await offer(entry, to: snapshot, reuseKey: key, decision: decision, trigger: trigger)
        }
    }

    private func heldTransfer(for id: UUID) -> HeldTransfer {
        guard let tid = transferOf[id], let transfer = model?.transfers[tid] else { return HeldTransfer.none }
        return transfer.state.isActive ? .active : .ended
    }

    private func offer(_ entry: Entry, to peer: PeerSnapshot, reuseKey: UInt64?, decision: ReofferDecision,
                       trigger: ReofferTrigger) async {
        guard let store, let model else { return }
        let id = entry.id
        if entry.folder == .ready {
            // One rename: if the job has gone (removed, or claimed already), there is nothing to do.
            do {
                guard try store.claim(id) != nil else { return }
            } catch {
                Self.log.error("claim \(id, privacy: .public): \(String(describing: error), privacy: .public)")
                return
            }
            model.notifier.withdrawOutboxReady(id)
        }
        busy.insert(id)
        reload()
        defer {
            busy.remove(id)
            reload()
        }
        var job = entry.job
        // An ended record from an earlier offer: the new offer replaces it.
        if let old = transferOf[id] {
            unmap(old)
            await model.forgetQueuedRecord(old)
        }
        job.autoAttempts = ReofferPolicy.autoAttempts(afterActingOn: decision, for: job, trigger: trigger)
        peerUsed(peer.id)
        switch job.payload {
        case .text(let text) where !SharedText.sendsAsFile(text, acceptsText: peer.acceptsText):
            await sendText(job, text, to: peer.id)
        case .text(let text):
            do {
                job = try storeAsFile(job, text: text)
            } catch {
                job.lastKnownState = .failed
                job.lastError = "Couldn't prepare the text: \(error.localizedDescription)"
                write(job, in: .sending)
                requeue(id)
                return
            }
            await sendFiles(job, to: peer.id, reuseKey: nil)
        case .files:
            await sendFiles(job, to: peer.id, reuseKey: reuseKey)
        }
    }

    private func sendText(_ job: OutboxJob, _ text: String, to peer: ConnectID) async {
        guard let model else { return }
        var job = job
        // Recorded before the call: upstream stores a text as it arrives (src/server.py:721-735),
        // so if this process dies during the call, the next launch must not send it again by
        // itself. A failed text waits for a tap (`ReofferPolicy`).
        var unconfirmed = job
        unconfirmed.lastKnownState = .failed
        unconfirmed.lastError = "Not confirmed; it may have arrived."
        write(unconfirmed, in: .sending)
        do {
            try await model.sendQueuedText(text, to: peer)
        } catch let error as WarpError where error.isPreflight {
            // Nothing went out: the job goes back exactly as it was.
            write(job, in: .sending)
            requeue(job.id)
            return
        } catch {
            // The call went out, so the text may have arrived. It now waits for a tap.
            job.lastKnownState = .failed
            job.lastError = error.localizedDescription
            write(job, in: .sending)
            requeue(job.id)
            // Out of the front, the sheet may have closed on "Sending from …" while the call
            // ran, and nobody else says that the text now needs a tap.
            if model.backgroundPhase != .foreground, let entry = locate(job.id), entry.folder == .ready {
                await postNotice(entry)
            }
            return
        }
        job.lastKnownState = .finished
        write(job, in: .sending)
        finish(job.id)
    }

    /// `job` is the job as it was before the call. What `networkSuspended` records meanwhile comes
    /// from the offer's gate, which every write below consults, so none of them undoes it. Only an
    /// offer the core refused before anything went out takes back the count of a new job as offered.
    private func sendFiles(_ job: OutboxJob, to peer: ConnectID, reuseKey: UInt64?) async {
        guard let store, let model, case .files(let files) = job.payload else { return }
        var job = job
        let items = store.itemsURL(job.id, in: .sending)
        let urls = files.map { items.appending(path: $0.name, directoryHint: .inferFromPath) }
        var key = reuseKey
        // This offer's gate: the receiver's pull starts only through it (decision 10). None while
        // the app is leaving the network, which may have begun since `act` looked (`offer` may
        // wait to forget an old record first): a gate opened then would miss `networkSuspended`,
        // or the offer would go out before the queued suspend. Nothing went out; the job goes
        // back as is. Opened in the same main-actor turn as the check of the phase, so a suspend
        // from now on withdraws it.
        guard model.backgroundPhase != .suspended, let opened = gates.open(job.id) else {
            requeue(job.id)
            return
        }
        let gate = opened.gate
        while true {
            do {
                let tid = try await model.sendQueued(urls, to: peer,
                                                     options: SendOptions(reuseKey: key, compress: job.compress),
                                                     mayStart: { gate.startPull() })
                if gate.isWithdrawn {
                    // The app left the network while the offer was on its way: no pull can start,
                    // so it is withdrawn and goes out again under a new key. Recorded first:
                    // telling the device may take `withdrawRPC`, and the process may be frozen
                    // meanwhile.
                    job = ReofferPolicy.afterWithdrawal(of: job, pullStarted: false)
                    job.lastKnownState = .failed
                    job.lastError = Self.withdrawnText
                    write(job, in: .sending)
                    // A record that has ended already is left as it is, and says how. The receiver
                    // may have declined before the withdrawal reached it; that event came before
                    // `map`, so only the record knows, and the decline stands.
                    let ended = await model.withdrawQueued([tid])[tid] ?? model.transfers[tid]?.state
                    let settlement = ReofferPolicy.settlement(ofWithdrawnCall: job,
                                                              receiverDeclined: ended == .cancelledByReceiver)
                    switch settlement {
                    case .declined(let declined):
                        // Marked first, as in `apply`; its record stays, as any declined share's.
                        write(declined, in: .sending)
                        finish(declined.id)
                    case .requeue:
                        await model.forgetQueuedRecord(tid)
                        requeue(job.id)
                    }
                    return
                }
                map(tid, to: job.id)
                setOffer(tid.key, on: &job)
                // Its events before `map` were dropped, and `setOffer` cleared the flag for the new key.
                if gate.wasPulled { job.reachedTransfer = true }
                job.lastKnownState = .waiting
                job.lastError = nil
                write(job, in: .sending)
                // Events that came before the id was known were not applied.
                if let transfer = model.transfers[tid] { apply(transfer, to: job.id) }
                return
            } catch {
                let warp = error.underlying as? WarpError
                if key != nil, warp == .keyNotReusable, !gate.isWithdrawn {
                    // Held under that key already, or not handed out in this boot: use a new one.
                    key = nil
                    job.offer = nil
                    continue
                }
                if error.key == nil, warp?.isPreflight == true {
                    // Nothing went out, so a suspend finds nothing of this offer to withdraw.
                    gates.refused(opened)
                    // One came during the call and counted a new job as offered: it was not.
                    if gate.isWithdrawn, job.lastKnownState == .new, var current = locate(job.id),
                       current.job.lastKnownState == .waiting, current.job.offer == nil {
                        current.job.lastKnownState = .new
                        write(current.job, in: current.folder)
                    }
                    requeue(job.id)
                    return
                }
                if gate.isWithdrawn {
                    // Withdrawn meanwhile: whatever reached the device, its key is never reused.
                    job.offer = nil
                } else if let left = error.key {
                    // The offer may have reached the device under this key: the next one reuses it.
                    setOffer(left, on: &job)
                }
                if gate.wasPulled { job.reachedTransfer = true }
                job.lastKnownState = .failed
                job.lastError = gate.isWithdrawn ? Self.withdrawnText : error.underlying.localizedDescription
                write(job, in: .sending)
                requeue(job.id)
                return
            }
        }
    }

    /// The job is now offered under `key`. `reachedTransfer` was about the row of the key before
    /// (a tap re-sends under a new one, and the old key is never offered again); the new row has
    /// not been pulled. Without this, a re-sent job would never get the same-key re-offer.
    private func setOffer(_ key: UInt64, on job: inout OutboxJob) {
        let offer = OutboxJob.Offer(key: key, boot: boot ?? "")
        if job.offer != offer { job.reachedTransfer = false }
        job.offer = offer
    }

    /// Offers the ended transfer again under its key.
    private func retry(_ job: OutboxJob, as tid: TransferID, decision: ReofferDecision,
                       trigger: ReofferTrigger) async {
        guard store != nil, let model else { return }
        let id = job.id
        let attempts = ReofferPolicy.autoAttempts(afterActingOn: decision, for: job, trigger: trigger)
        busy.insert(id)
        defer {
            busy.remove(id)
            reload()
        }
        // Events during the call update job.json, so it is read again afterwards, wherever it is
        // now: a withdrawal (decision 10) may have sent it back to ready/ meanwhile.
        do {
            try await model.retryQueued(tid)
        } catch let error as WarpError where error.isPreflight {
            return
        } catch {
            guard var current = locate(id) else { return }
            current.job.autoAttempts = attempts
            current.job.lastError = error.localizedDescription
            write(current.job, in: current.folder)
            return
        }
        guard var current = locate(id) else { return }
        current.job.autoAttempts = attempts
        write(current.job, in: current.folder)
    }

    /// A text the device cannot take as a message goes as "Shared text.txt", which needs an
    /// Accept. Only for a job this process holds in sending/.
    private func storeAsFile(_ job: OutboxJob, text: String) throws -> OutboxJob {
        guard let store else { throw OutboxError.notFound(job.id) }
        let items = store.itemsURL(job.id, in: .sending)
        try FileManager.default.createDirectory(at: items, withIntermediateDirectories: true)
        let data = Data(text.utf8)
        try data.write(to: items.appending(path: SharedText.fileName, directoryHint: .notDirectory), options: .atomic)
        var job = job
        job.payload = .files([OutboxJob.File(name: SharedText.fileName, bytes: UInt64(data.count),
                                             uti: UTType.utf8PlainText.identifier)])
        job.compress = true
        try store.writeJob(job, in: .sending)
        return job
    }

    /// In the grace period, a new job that cannot go now gets the app's "Ready to send"
    /// notification, once.
    private func noticeIfWaiting(_ id: UUID) async {
        guard let store, let entry = locate(id), entry.folder == .ready,
              entry.job.lastKnownState == .new, !seenInFront.contains(id), !noticed.contains(id),
              !store.isNoticed(id) else { return }
        await postNotice(entry)
    }

    /// Posts the job's "Ready to send" and leaves the marker that tells the sheet not to post its
    /// own.
    private func postNotice(_ entry: Entry) async {
        guard let store, let model else { return }
        let id = entry.id
        noticed.insert(id)
        let posted = await model.notifier.postOutboxReady(job: id, summary: entry.job.summary,
                                                          device: deviceName(entry.job.target))
        guard posted else { return }
        // Tells the sheet not to post its own.
        do {
            try store.markNoticed(id)
        } catch {
            Self.log.error("notice marker: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: The user's actions

    /// Send now: a tap, which may re-offer what the automatic rules hold back.
    func sendNow(_ id: UUID) {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        enqueue { [weak self] in
            guard let self else { return }
            self.busy.remove(id)
            await self.act(on: id, trigger: .userTap)
        }
    }

    /// Points the job at another device, under a new key, and sends it.
    func send(_ id: UUID, to peer: PeerSnapshot) {
        send(id, toTarget: Self.target(peer))
    }

    private func send(_ id: UUID, toTarget target: OutboxJob.Target) {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        enqueue { [weak self] in
            guard let self else { return }
            // Busy until then, so Remove cannot run halfway through.
            let moved = await self.retarget(id, to: target)
            self.busy.remove(id)
            if moved { await self.act(on: id, trigger: .userTap) }
        }
    }

    private func retarget(_ id: UUID, to target: OutboxJob.Target) async -> Bool {
        guard let model, var entry = locate(id) else { return false }
        if let tid = transferOf[id] {
            guard model.transfers[tid]?.state.isActive != true else { return false }
            unmap(tid)
            await model.forgetQueuedRecord(tid)
            requeue(id)
            guard let moved = locate(id) else { return false }
            entry = moved
        }
        point(entry, at: target)
        return true
    }

    static func target(_ peer: PeerSnapshot) -> OutboxJob.Target {
        OutboxJob.Target(peer: peer.id.rawValue, title: peer.title, address: peer.address)
    }

    /// A known device from peers.json, which may not be online.
    static func target(_ entry: PeerEntry) -> OutboxJob.Target {
        OutboxJob.Target(peer: entry.id, title: entry.title, address: entry.address)
    }

    /// Writes `target` as the job's device, as a new offer.
    private func point(_ entry: Entry, at target: OutboxJob.Target) {
        gates.forget(entry.id)
        var job = entry.job
        job.target = target
        // What the old key or device saw says nothing about this one.
        job.offer = nil
        job.lastKnownState = .new
        job.reachedTransfer = false
        job.autoAttempts = 0
        job.lastError = nil
        write(job, in: entry.folder)
        peerUsed(ConnectID(rawValue: target.peer))
        reload()
    }

    /// Shares queued for `peer` in ready/ and sending/, which Forget Device deletes. Not those
    /// the share sheet holds in sheet/ while it sends them itself: they are its own, and stay.
    func queuedShares(for peer: ConnectID) -> [UUID] {
        entries.filter { $0.job.target?.peer == peer.rawValue }.map(\.id)
    }

    /// A share is being claimed or offered, or waits its turn after a tap, or its transfer runs:
    /// `canForget`, for every device at once.
    var isSendingShare: Bool {
        !busy.isEmpty || entries.contains { entry in
            guard let tid = transferOf[entry.id] else { return false }
            return model?.transfers[tid]?.state.isActive == true
        }
    }

    /// False while one of `peer`'s shares is being claimed or offered, or its transfer runs:
    /// forgetting the device would delete it mid-send.
    func canForget(_ peer: ConnectID) -> Bool {
        !entries.contains { entry in
            guard entry.job.target?.peer == peer.rawValue else { return false }
            if busy.contains(entry.id) { return true }
            guard let tid = transferOf[entry.id] else { return false }
            return model?.transfers[tid]?.state.isActive == true
        }
    }

    /// The user forgot `peer` (`AppModel.forget`). It leaves peers.json at once, not debounced,
    /// so that a sheet opened next does not list it, and the shares the confirmation counted are
    /// deleted (`remove` keeps one that is being offered or sent meanwhile). Shares queued after
    /// the confirmation stay, as do the sheet's own.
    func forgetDevice(_ peer: ConnectID, shares: [UUID]) {
        onlinePeers.remove(peer)
        if book.remove(peer.rawValue) { saveDirectoryNow() }
        for id in shares { remove(id) }
    }

    /// Deletes the job and its notification. Not while it is being offered or running.
    func remove(_ id: UUID) {
        guard let store, let model, !busy.contains(id) else { return }
        if let tid = transferOf[id] {
            guard model.transfers[tid]?.state.isActive != true else { return }
            unmap(tid)
            Task { await model.forgetQueuedRecord(tid) }
        }
        for folder in [Outbox.Folder.ready, .sending] {
            do {
                try store.remove(id, from: folder)
            } catch {
                Self.log.error("remove \(id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        model.notifier.withdrawOutboxReady(id)
        tapped.remove(id)
        gates.forget(id)
        reload()
    }

    /// Withdraws the offer, or stops the transfer.
    func cancel(_ id: UUID) {
        guard let tid = transferOf[id], mayCancel(tid) else { return }
        model?.cancel(tid)
    }

    /// Not while a re-offer builds its plan: the core then still makes the offer after the cancel,
    /// while the cancel's event has already deleted the share. Calculating is brief; the offer
    /// that follows can be cancelled. True for a transfer that is not a share's.
    func mayCancel(_ tid: TransferID) -> Bool {
        guard jobOf[tid] != nil else { return true }
        return model?.transfers[tid]?.state != .calculating
    }

    func dismissInterruptedNotice() {
        interruptedNotice = nil
    }

    /// A "Ready to send" notification was tapped: the job's device page, or the device list
    /// when it has no device yet. The notification says "Tap to send", so the job goes as a tap:
    /// a drain alone would hold back one older than 24 h. Usually the device is not online yet
    /// (the app has just launched or resumed), so the tap waits for it.
    func open(_ id: UUID) {
        guard let model else { return }
        reload()
        if let peer = entries.first(where: { $0.id == id })?.job.target?.peer {
            tapped.insert(id)
            model.show(ConnectID(rawValue: peer))
        } else {
            model.showDeviceList()
            // Opened for a share with no device ("Choose in Warp Transfer", its notification):
            // the device picker, over the list where its card waits.
            choose(id)
        }
        drain()
    }

    // MARK: Device picker

    /// The share the device picker is open for (`DevicePickerSheet`, owner 2026-12-17): one tap on
    /// a device sends it. `excluding` is the device it already waits for, on "Send to Another
    /// Device…".
    struct PickerRequest: Identifiable, Equatable {
        let id: UUID
        let excluding: ConnectID?
    }

    /// While it is open, `act` leaves its share alone. Closed: what was held goes on.
    var picker: PickerRequest? {
        didSet { if picker == nil, oldValue != nil { drain() } }
    }

    /// Where the app goes once the picker has closed (`pick`): selecting while the sheet animates
    /// away can lose the push on an iPhone.
    enum PickedPlace: Equatable {
        /// The device's page, where the share's card is.
        case device(ConnectID)
        /// The device list, whose cards include every share: the session does not know the device.
        case list
    }

    var pickedPlace: PickedPlace?

    /// Opens the device picker for a share, unless it is being claimed, offered or sent.
    func choose(_ id: UUID, excluding: ConnectID? = nil) {
        guard entries.contains(where: { $0.id == id }), !busy.contains(id), !isRunning(id) else { return }
        picker = PickerRequest(id: id, excluding: excluding)
    }

    /// The picker's tap: points the share at `peer` and sends it as a tap. A share with no
    /// transfer record (the usual case) gets its device at once, so that its card is on that
    /// device's page when it opens: the send itself waits its turn in `chain`, which an offer to
    /// a device that does not answer can hold for seconds. Otherwise as "Send to another device".
    ///
    /// A device that is not online (owner, 2026-12-17: "make them tappable"): the share waits for
    /// it as a tap, and goes when it is found while the app is in front. Its card says so.
    func pick(_ id: UUID, target: OutboxJob.Target) {
        // Being offered or sent already (`act` was under way when the picker opened): its card
        // shows that, and nothing is changed under it.
        guard !busy.contains(id) else { picker = nil; return }
        let peer = ConnectID(rawValue: target.peer)
        // Its page, if the session knows it; else the device list, where the card waits.
        pickedPlace = model?.peers[peer] != nil ? .device(peer) : .list
        guard transferOf[id] == nil, let entry = locate(id) else {
            // Queued before the hold ends, so the drain that closing starts finds it retargeted.
            send(id, toTarget: target)
            picker = nil
            return
        }
        point(entry, at: target)
        // A tap: neither the 24 h window nor the attempt count holds it back, even if the device
        // drops, or is not found yet, before its turn (`ReofferPolicy`). Only the drain acts on
        // it, once: closing the picker starts one, which sends it now if the device is online,
        // else when it is found.
        tapped.insert(id)
        picker = nil
    }

    /// When the app last sent something to `peer`; the picker lists the latest first.
    func lastUsed(_ peer: ConnectID) -> Date? {
        book[peer.rawValue]?.lastUsedAt
    }

    /// Devices from peers.json that are not online now, latest first, for the picker's "Not
    /// Online" rows: after a launch the session knows only what it has found so far. Not those
    /// with another group code: nothing can be sent to them.
    func recentDevices(excluding: ConnectID?) -> [PeerEntry] {
        PeerDirectory.arranged(PeerDirectory.kept(Array(book.entries.values), now: .now)).filter { entry in
            let id = ConnectID(rawValue: entry.id)
            return !onlinePeers.contains(id) && id != excluding && entry.lastState != .wrongGroupCode
        }
    }

    /// What the picker says about a share: "Photo · 259 kB", a file's name and type, or a
    /// message's first line. Nil once the share is gone or running.
    struct PickerItem: Equatable {
        enum Kind: Equatable { case media, file, folder, message, link }
        /// "Photo", "3 photos", "report.pdf", "Message".
        let title: String
        /// The size, or a message's first line.
        let detail: String
        let kind: Kind
        /// An image, video or PDF to make a thumbnail of: the first such item.
        let previewURL: URL?
        /// The type of a single item, for its icon.
        let type: UTType?
    }

    func pickerItem(_ id: UUID) -> PickerItem? {
        guard let store, let entry = entries.first(where: { $0.id == id }), !busy.contains(id), !isRunning(id)
        else { return nil }
        let job = entry.job
        switch job.payload {
        case .text:
            return PickerItem(title: job.summary, detail: job.detail, kind: job.isLink ? .link : .message,
                              previewURL: nil, type: nil)
        case .files(let files):
            let types = files.map { $0.uti.flatMap(UTType.init) }
            let previewable = { (type: UTType?) in
                type.map { $0.conforms(to: .image) || $0.conforms(to: .movie) || $0.conforms(to: .pdf) } ?? false
            }
            let preview = zip(files, types).first { previewable($0.1) }.map {
                store.itemsURL(id, in: entry.folder).appending(path: $0.0.name, directoryHint: .notDirectory)
            }
            let allMedia = !types.isEmpty && types.allSatisfy { $0?.conforms(to: .image) == true || $0?.conforms(to: .movie) == true }
            let kind: PickerItem.Kind = if allMedia {
                .media
            } else if files.count == 1, types[0]?.conforms(to: .directory) == true {
                .folder
            } else {
                .file
            }
            return PickerItem(title: job.summary, detail: job.detail, kind: kind, previewURL: preview,
                              type: files.count == 1 ? types[0] : nil)
        }
    }

    /// Its transfer is offered or running.
    private func isRunning(_ id: UUID) -> Bool {
        guard let tid = transferOf[id] else { return false }
        return model?.transfers[tid]?.state.isActive == true
    }

    // MARK: Cards

    var hasCards: Bool { !entries.isEmpty || !sheetJobs.isEmpty || interruptedNotice != nil }

    /// Every job (nil), or the jobs for one device, oldest first: the sheet's own among the rest.
    func cards(for peer: ConnectID?) -> [OutboxCard] {
        let matches = { (job: OutboxJob) in peer == nil || job.target?.peer == peer?.rawValue }
        let listed = sheetJobs.filter(matches).map { (job: $0, card: sheetCard($0)) }
            + entries.filter { matches($0.job) }.map { (job: $0.job, card: card($0)) }
        return listed
            .sorted { ($0.job.createdAt, $0.job.id.uuidString) < ($1.job.createdAt, $1.job.id.uuidString) }
            .map(\.card)
    }

    /// A share the sheet is sending itself: read-only, since the sheet owns it until it ends or
    /// this takes it over. While the sheet's lease is live, its stage and progress.
    private func sheetCard(_ job: OutboxJob) -> OutboxCard {
        let peer = job.target.map { ConnectID(rawValue: $0.peer) }
        let device = deviceName(job.target)
        let progress = sheetLease?.progress(of: job.id, now: .now, boot: boot)
        let step: String? = switch progress?.stage {
        case .connecting?: "Connecting to \(device ?? "the device")…"
        case .waiting?: "Waiting for \(device ?? "the device") to accept"
        case .pulling?: progress?.fraction == nil ? "Sending…" : nil
        case .settling?: "Finishing…"
        default: nil
        }
        return OutboxCard(id: job.id, title: job.summary, detail: job.detail, device: device, peer: peer, address: nil,
                          isOnline: peer.map { onlinePeers.contains($0) } ?? false,
                          status: .fromShareSheet(step: step, progress: progress?.fraction), activeTransfer: nil)
    }

    private func card(_ entry: Entry) -> OutboxCard {
        let job = entry.job
        let peer = job.target.map { ConnectID(rawValue: $0.peer) }
        let isOnline = peer.map { onlinePeers.contains($0) } ?? false
        var active: TransferID?
        let status: OutboxCard.Status
        if let tid = transferOf[job.id], let transfer = model?.transfers[tid], transfer.state.isActive {
            // No Cancel while it builds its plan (`mayCancel`).
            active = mayCancel(tid) ? tid : nil
            switch transfer.state {
            case .waitingForPermission: status = .waitingForAccept
            case .transferring: status = .sending(progress: transfer.progress)
            default: status = .sending(progress: nil)
            }
        } else if busy.contains(job.id) {
            status = .sending(progress: nil)
        } else if job.target == nil {
            status = .chooseDevice
        } else if ReofferPolicy.decide(job: job, currentBoot: boot, heldTransfer: heldTransfer(for: job.id), now: .now,
                                       trigger: tapped.contains(job.id) ? .userTap : .automatic) == .waitForTap {
            let old = Date.now.timeIntervalSince(job.createdAt) >= ReofferPolicy.automaticWindow
            status = .notSent(reason: job.lastError ?? (old ? "Shared more than a day ago." : nil))
        } else if !isOnline {
            status = .waitingForDevice
        } else if job.lastKnownState == .new || job.lastKnownState == .waiting {
            // About to go: the drain that the device coming online started is on its way.
            status = .sending(progress: nil)
        } else {
            status = .notSent(reason: job.lastError)
        }
        return OutboxCard(id: job.id, title: job.summary, detail: job.detail, device: deviceName(job.target), peer: peer,
                          address: job.target?.address, isOnline: isOnline, status: status, activeTransfer: active)
    }

    /// How cards and notifications name a job's device: by host name, which says which machine it
    /// is (upstream's title is its user's full name, the same on every machine they have), else by
    /// the title the share sheet stored. Matches the sheet's own wording.
    private func deviceName(_ target: OutboxJob.Target?) -> String? {
        guard let target else { return nil }
        let live = model?.peers[ConnectID(rawValue: target.peer)]
        let title = live?.title ?? target.title
        let host = (live?.shownHost ?? book[target.peer]?.shownHost ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty || host.caseInsensitiveCompare(title) == .orderedSame ? title : host
    }

    // MARK: identity.json

    /// Writes identity.json if it changed: at launch, when the display name or the ports change,
    /// and when the Local Network permission is seen. The sheet sends messages and files under
    /// this identity and never makes one of its own.
    ///
    /// The ports are `AppModel.sessionPorts`: those the session was last started with, or starts
    /// with next, and none while a change of ports is applied. A sheet sending files binds these
    /// two, and the second bind fails: that is the lock between the two processes (§18.10 step 2,
    /// coexistence point 2). Without ports the sheet leaves files to the app (`.noPorts`).
    func publishIdentity() {
        guard let root, let model else { return }
        // The ConnectID in use, not the stored one: after a name conflict the store already holds
        // the next one, which takes effect only at the next launch.
        let ports = model.sessionPorts
        let identity = AppIdentity(connectID: model.session.connectID.rawValue, hostname: model.hostname,
                                   displayName: model.settings.displayName, localNetwork: localNetwork,
                                   port: ports?.port, authPort: ports?.authPort)
        guard identity != publishedIdentity else { return }
        let file = IdentityFile(root: root)
        do {
            try file.write(identity)
            publishedIdentity = identity
        } catch {
            Self.log.error("identity: \(String(describing: error), privacy: .public)")
            // Fail closed: ports that could not be withdrawn must not stay for a sheet to bind
            // while the session moves to others. Without the file the sheet sends nothing itself.
            guard identity.ports == nil, publishedIdentity?.ports != nil else { return }
            do {
                try FileManager.default.removeItem(at: file.url)
                publishedIdentity = nil
            } catch {
                Self.log.fault("identity keeps old ports: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func setLocalNetwork(_ state: AppIdentity.LocalNetwork) {
        guard localNetwork != state else { return }
        localNetwork = state
        publishIdentity()
    }

    // MARK: Messages the sheet sent

    /// Adds what the sheet sent by itself to the devices' messages, oldest first. Each file is
    /// deleted only once its note is in `AppModel.notes`, so a crash shows it again rather than
    /// losing it, and a note already there is not added twice.
    private func importSentNotes(sweeping: Bool = false) {
        guard let root, let model, let journal = try? SentNotesJournal(root: root) else { return }
        if sweeping { journal.sweep() }
        let pending = journal.pending()
        for name in pending.unreadable where reportedUnreadable.insert("SentNotes/\(name)").inserted {
            Self.log.error("unreadable sent note \(name, privacy: .public)")
        }
        for note in pending.notes where !importedNotes.contains(note.id) {
            let peer = ConnectID(rawValue: note.peer)
            model.addNoteSentFromShare(id: note.id, text: note.text, to: peer, date: note.sentAt)
            peerUsed(peer, at: note.sentAt)
            importedNotes.insert(note.id)
        }
        // The use is in peers.json before its record goes (`PeerDirectory.pendingUses`): a sheet
        // that reads the file next finds it in one or the other.
        if directorySave != nil { saveDirectoryNow() }
        for note in pending.notes {
            do {
                try journal.remove(note.id)
            } catch {
                Self.log.error("sent note \(note.id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: Files the sheet sends itself

    /// Takes over the jobs in sheet/ whose sheet has gone (killed, frozen for 30 s, another
    /// boot), imports what a sheet delivered, and lists sheet/ for the cards. At launch, on
    /// foreground, on the signal, and every 10 s while a job is in sheet/ or a takeover was cut
    /// short (§18.10 step 2, coexistence point 5).
    ///
    /// Synchronous on the main actor, so two sweeps never overlap: the takeover is a few renames
    /// and small writes per job. A job taken over lands in ready/ in a shape `ReofferPolicy`
    /// knows (new with no key, or pulled and waiting for a tap), and goes on from there like any
    /// other share; a drain after this sends it.
    @discardableResult
    private func sweepSheet() -> Outbox.SheetSweepReport? {
        guard let store, let root else { return nil }
        let report = store.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: root),
                                             isSent: { self.sentFiles?.contains($0) ?? false }, currentBoot: boot)
        logSheetSweep(report)
        importSentFiles()
        reload()
        if report.wantsAnotherSweep(jobsInSheet: sheetFolders) {
            nextSheetSweep = ContinuousClock.now + DirectFileLimits.sheetSweep
            watchSheet()
        } else {
            nextSheetSweep = nil
        }
        return report
    }

    private func logSheetSweep(_ report: Outbox.SheetSweepReport) {
        guard !report.takenOver.isEmpty || !report.removed.isEmpty || !report.unreadable.isEmpty
                || !report.retry.isEmpty else {
            if !report.kept.isEmpty { Self.log.debug("sheet sweep: \(report.kept.count) held by a sheet") }
            return
        }
        Self.log.notice("""
            sheet sweep: \(report.kept.count) held, \(report.takenOver.count) taken over, \
            \(report.removed.count) removed, \(report.unreadable.count) unreadable, \(report.retry.count) to retry
            """)
        for job in report.takenOver {
            Self.log.notice("""
                took over \(job.id, privacy: .public) from the sheet as \(job.lastKnownState.rawValue, privacy: .public)\
                \(job.reachedTransfer ? ", pulled" : "", privacy: .public)
                """)
        }
    }

    /// Sweeps when `nextSheetSweep` comes, and reads the lease every second meanwhile, so the
    /// card of a share the sheet is sending follows it. Ends once no sweep is due.
    private func watchSheet() {
        guard sheetWatch == nil else { return }
        sheetWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                guard let due = self.nextSheetSweep else {
                    self.sheetWatch = nil
                    return
                }
                guard ContinuousClock.now >= due else {
                    self.refreshSheetLease()
                    continue
                }
                if let report = self.sweepSheet(), !report.takenOver.isEmpty || !report.unreadable.isEmpty {
                    self.drain()
                }
            }
        }
    }

    /// The lease for the cards: only while one of `sheetJobs` is listed, and only while live, so a
    /// sheet that stops renewing stops showing progress.
    private func refreshSheetLease() {
        var lease: SheetLease?
        if !sheetJobs.isEmpty, let root, let read = SheetLeaseFile(root: root).read(),
           read.isLive(now: .now, boot: boot) {
            lease = read
        }
        if lease != sheetLease { sheetLease = lease }
    }

    /// Shares of files the sheet delivered by itself. Decision 9: they only mark the device used.
    /// A job the app took over meanwhile under the same id was delivered after all, so it is
    /// removed, and then the record (`SentFilesImport`). A record whose job is still in sheet/ or
    /// takeover/ waits for the sweep to remove the job, and one whose job is being offered again
    /// waits for that offer to end.
    private func importSentFiles() {
        guard let store, let sentFiles else { return }
        let pending = sentFiles.pending()
        for name in pending.unreadable where reportedUnreadable.insert("SentFiles/\(name)").inserted {
            Self.log.error("unreadable sent files \(name, privacy: .public)")
        }
        for record in pending.records {
            peerUsed(ConnectID(rawValue: record.peer), at: record.sentAt)
        }
        // The use is in peers.json before its record goes (`PeerDirectory.pendingUses`).
        if directorySave != nil { saveDirectoryNow() }
        var removedJob = false
        for record in pending.records {
            let id = record.id
            let offered = transferOf[id].flatMap { model?.transfers[$0]?.state.isActive } ?? false
            switch SentFilesImport.action(jobAt: store.place(of: id), inUse: busy.contains(id) || offered) {
            case .keep:
                continue
            case .removeJob(let folder):
                Self.log.notice("""
                    \(id, privacy: .public) was delivered from the share sheet: removing it from \
                    \(folder.rawValue, privacy: .public)/
                    """)
                if let tid = transferOf[id], let model {
                    unmap(tid)
                    Task { await model.forgetQueuedRecord(tid) }
                }
                do {
                    // Gone meanwhile: the next import finds no job and removes the record.
                    guard try store.remove(id, from: folder) else { continue }
                } catch {
                    Self.log.error("remove \(id, privacy: .public): \(String(describing: error), privacy: .public)")
                    continue
                }
                model?.notifier.withdrawOutboxReady(id)
                tapped.remove(id)
                gates.forget(id)
                removedJob = true
            case .removeRecord:
                break
            }
            do {
                try sentFiles.remove(id)
            } catch {
                Self.log.error("sent files \(id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        if removedJob { reload() }
    }

    // MARK: peers.json

    /// The user sent something to this device: the sheet lists it first next time. A device not
    /// kept yet (seen, but never online) is kept from now on; a stranger never is (`PeerBook`).
    func peerUsed(_ peer: ConnectID, at date: Date = .now) {
        guard store != nil else { return }
        guard var entry = book[peer.rawValue] ?? model?.peers[peer].map(entry(from:)),
              // A message the sheet sent is imported later; it must not make a later choice look older.
              (entry.lastUsedAt ?? .distantPast) < date else { return }
        entry.lastUsedAt = date
        if book.store(entry) { scheduleDirectorySave() }
    }

    /// A snapshot of a device: kept in peers.json if it is worth keeping and no stranger's, or
    /// dropped (`PeerBook.store`). A device seen with another group code that the user did not
    /// add by address is never written, also by its later snapshots (offline, connecting after a
    /// Refresh or a resume, unreachable), and one never online with us, never added and never
    /// used is not written until it is.
    private func record(_ peer: PeerSnapshot) {
        if book.store(entry(from: peer)) { scheduleDirectorySave() }
    }

    /// The device's entry as `peer` updates it: the one kept, else a new one.
    private func entry(from peer: PeerSnapshot) -> PeerEntry {
        var entry = book.entry(for: peer.id.rawValue, title: peer.title, acceptsText: peer.acceptsText, now: .now)
        // The name and whether it takes messages come with the peer's machine info, which only an
        // online snapshot carries. Before that (connecting, after a relaunch) a snapshot has
        // placeholders, the host name and "no messages", which must not replace what was learnt
        // last time: the sheet would show "iOS-device" and send a text to it as a file. The title
        // of a device never seen online still follows the snapshot (`PeerEntry.take`).
        if peer.state == .online { entry.acceptsText = peer.acceptsText }
        // What the sheet shows, rendered here so the extension needs no rules of its own. A
        // snapshot of a device known only by address keeps what discovery found before; the
        // machine line is drawn from what is stored, against the stored title.
        entry.take(PeerEntry.Look(title: peer.title, host: peer.shownHost, kind: peer.deviceType?.kind.label,
                                  symbol: peer.symbolName, fromDiscovery: !peer.isManual),
                   isOnline: peer.state == .online)
        entry.machine = DeviceNames.machineLine(title: entry.title, host: entry.shownHost,
                                                type: entry.kind.flatMap { $0.isEmpty ? nil : $0 })
        // Only DNS-SD says it, so a snapshot of a device known only by address keeps what it said.
        if !peer.isManual { entry.keepsFinishedItems = peer.keepsFinishedItems }
        // The raw host name: DirectRoute checks the certificate's CN against it.
        entry.hostname = TerminalText.sanitized(peer.hostname)
        if let address = peer.address {
            // Where the sheet can send a message itself; kept with the address they belong to.
            entry.address = address
            entry.port = peer.port
            entry.authPort = peer.authPort
            entry.apiVersion = peer.apiVersion
        }
        let state: PeerEntry.LastState = switch peer.state {
        case .online: .online
        case .wrongGroupCode: .wrongGroupCode
        default: .other
        }
        entry.sighted(state, isManual: peer.isManual, isUserAdded: peer.isUserAdded, at: .now)
        return entry
    }

    /// They were online until now.
    private func wentOffline(_ ids: Set<ConnectID>) {
        guard !ids.isEmpty else { return }
        let now = Date.now
        for id in ids {
            onlinePeers.remove(id)
            guard var entry = book[id.rawValue] else { continue }
            entry.lastOnlineAt = now
            if entry.lastState == .online { entry.lastState = .other }
            book.store(entry)
        }
        scheduleDirectorySave()
    }

    /// A job's device was chosen in the sheet: that counts as using it.
    private func noteTargetsUsed() {
        var changed = false
        for entry in entries {
            guard let target = entry.job.target, var peer = book[target.peer],
                  (peer.lastUsedAt ?? .distantPast) < entry.job.createdAt else { continue }
            peer.lastUsedAt = entry.job.createdAt
            if book.store(peer) { changed = true }
        }
        if changed { scheduleDirectorySave() }
    }

    /// At most one write a second.
    private func scheduleDirectorySave() {
        guard directorySave == nil else { return }
        directorySave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveDirectoryNow()
        }
    }

    private func saveDirectoryNow() {
        directorySave?.cancel()
        directorySave = nil
        guard let root else { return }
        // Without strangers, entries not worth keeping and expired entries (`PeerDirectory.kept`),
        // which then leave memory too; the strangers stay known (`PeerBook.keepOnly`). Before an
        // entry goes as unused, what the sheet did that is not imported yet counts (`pendingUses`):
        // a save due when the app was suspended runs on resume before the import. Read only then:
        // it lists folders.
        let now = Date.now
        let peers = Array(book.entries.values)
        let uses = store.flatMap { store in
            peers.contains { $0.isExpired(at: now) || !$0.isWorthKeeping } ? PeerDirectory.pendingUses(outbox: store) : nil
        } ?? [:]
        let kept = PeerDirectory.kept(peers, now: now, pendingUses: uses)
        do {
            try PeerDirectory(root: root).save(kept, now: now)
        } catch {
            Self.log.error("peers: \(String(describing: error), privacy: .public)")
        }
        book.keepOnly(kept)
    }

    // MARK: Details

    private func reload() {
        guard let store else { return }
        // sheet/ first: a job the sheet hands off meanwhile is then listed twice (and shown once)
        // rather than missed.
        let sheet = store.jobs(in: .sheet)
        let ready = store.jobs(in: .ready)
        let sending = store.jobs(in: .sending)
        for bad in ready.unreadable + sending.unreadable where reportedUnreadable.insert(bad.folderName).inserted {
            Self.log.error("unreadable job \(bad.folderName, privacy: .public): \(bad.reason, privacy: .public)")
        }
        for bad in sheet.unreadable where reportedUnreadable.insert("sheet/\(bad.folderName)").inserted {
            Self.log.error("unreadable sheet job \(bad.folderName, privacy: .public): \(bad.reason, privacy: .public)")
        }
        let listed = (ready.jobs.map { Entry(job: $0, folder: .ready) } + sending.jobs.map { Entry(job: $0, folder: .sending) })
            .filter { !$0.job.lastKnownState.isFinal }
            .sorted { ($0.job.createdAt, $0.id.uuidString) < ($1.job.createdAt, $1.id.uuidString) }
        if listed != entries { entries = listed }
        let queued = Set(listed.map(\.id))
        let held = sheet.jobs.filter { !$0.lastKnownState.isFinal && !queued.contains($0.id) }
        if held != sheetJobs { sheetJobs = held }
        sheetFolders = sheet.jobs.count + sheet.unreadable.count
        refreshSheetLease()
        noteTargetsUsed()
    }

    /// The job as it is on disk now.
    private func locate(_ id: UUID) -> Entry? {
        guard let store else { return nil }
        for folder in [Outbox.Folder.ready, .sending] {
            if let job = try? store.readJob(id, in: folder), job.id == id { return Entry(job: job, folder: folder) }
        }
        return nil
    }

    private func write(_ job: OutboxJob, in folder: Outbox.Folder) {
        do {
            try store?.writeJob(job, in: folder)
        } catch {
            Self.log.error("write \(job.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private func requeue(_ id: UUID) {
        do {
            try store?.requeue(id)
        } catch {
            Self.log.error("requeue \(id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        reload()
    }
}

/// One "From Share" card, as `OutboxSection` shows it.
struct OutboxCard: Identifiable, Equatable {
    enum Status: Equatable {
        case chooseDevice
        case waitingForDevice
        case waitingForAccept
        case sending(progress: Double?)
        case notSent(reason: String?)
        /// The share sheet is sending it itself (§18.10 step 2): read-only. `step` says how far,
        /// while the sheet's lease is live ("Waiting for thinkbook to accept"); `progress` once
        /// the receiver pulls.
        case fromShareSheet(step: String?, progress: Double?)
    }

    let id: UUID
    /// "3 photos", "report.pdf", "Message".
    let title: String
    /// The size, or a message's first line.
    let detail: String
    /// The device's name; nil when none was chosen.
    let device: String?
    let peer: ConnectID?
    let address: String?
    let isOnline: Bool
    let status: Status
    /// The transfer to cancel while it is offered or running.
    let activeTransfer: TransferID?
}

extension OutboxJob {
    /// "Photo", "3 photos", "1 photo, 2 videos", "report.pdf", "3 files", "5 items", "Message"
    /// or "Link": what the sheet called it.
    var summary: String {
        switch payload {
        case .text:
            return isLink ? "Link" : "Message"
        case .files(let files):
            let types = files.map { $0.uti.flatMap(UTType.init) }
            let photos = types.count { $0?.conforms(to: .image) == true }
            let videos = types.count { $0?.conforms(to: .image) != true && $0?.conforms(to: .movie) == true }
            if !files.isEmpty, photos + videos == files.count {
                switch (photos, videos) {
                case (1, 0): return "Photo"
                case (_, 0): return "\(photos) photos"
                case (0, 1): return "Video"
                case (0, _): return "\(videos) videos"
                default: return "\(Self.counted(photos, "photo")), \(Self.counted(videos, "video"))"
                }
            }
            if files.count == 1 { return TerminalText.sanitized(files[0].name) }
            return photos + videos == 0 ? "\(files.count) files" : "\(files.count) items"
        }
    }

    /// The size, or the first line of a message.
    var detail: String {
        switch payload {
        case .files: totalBytes.byteCount
        case .text(let text):
            TerminalText.sanitized(text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
        }
    }

    /// A link travels as "title\nURL", or the URL alone (`SharedText.linkMessage`).
    var isLink: Bool {
        guard case .text(let text) = payload else { return false }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count <= 2, let last = lines.last,
              let url = URL(string: last.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil
        else { return false }
        return true
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }
}

private extension WarpError {
    /// Refused before anything went out.
    var isPreflight: Bool {
        switch self {
        case .notRunning, .unknownPeer, .peerNotOnline: true
        default: false
        }
    }
}

// MARK: - A share sheet that sends files itself

/// What `AppModel` sees of a share sheet sending files on the app's ports (§18.10 step 2,
/// coexistence point 4): the sheet's lease, net.wanted to ask for the ports back, and
/// net.released, which ends a wait at once. The other way round: sheet.wants-network, a sheet
/// asking the app to leave the network (`onWantsNetwork`), and app.left-network, the answer.
@MainActor
final class SheetLink {
    /// The lease's boot is judged against this one.
    let boot = currentBootID()
    /// Set by `AppModel`: a sheet posted sheet.wants-network.
    var onWantsNetwork: (@MainActor () -> Void)?
    private let leaseFile: SheetLeaseFile
    private var observer: OutboxSignalObserver?
    private var wantsObserver: OutboxSignalObserver?
    /// The pause under way, which net.released cuts short.
    private var pausing: Task<Void, Never>?
    private static let log = Logger(subsystem: "com.streamx3.warptransfer.ios", category: "outbox")

    init(root: URL) {
        leaseFile = SheetLeaseFile(root: root)
        do {
            observer = try OutboxSignalObserver(name: OutboxSignal.networkReleased, queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.pausing?.cancel() }
            }
        } catch {
            // Waits then end on the poll alone, at most 250 ms later.
            Self.log.error("\(error.description, privacy: .public)")
        }
        do {
            wantsObserver = try OutboxSignalObserver(name: OutboxSignal.sheetWantsNetwork, queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.onWantsNetwork?() }
            }
        } catch {
            // The sheet's wait then runs out, and its share waits for a tap as before.
            Self.log.error("\(error.description, privacy: .public)")
        }
    }

    /// app.left-network: the session has left the network and its ports are free.
    func postLeftNetwork() {
        if !OutboxSignal.post(name: OutboxSignal.appLeftNetwork) { Self.log.error("could not post app.left-network") }
    }

    /// sheet-session.json as it is now; nil if missing or unreadable, which holds nothing.
    func lease() -> SheetLease? {
        leaseFile.read()
    }

    /// net.wanted: a sheet still connecting or waiting for an Accept hands its share to the app
    /// at once, and one whose receiver is pulling finishes first (about 20 s at most).
    func askForNetwork() {
        if !OutboxSignal.post(name: OutboxSignal.networkWanted) { Self.log.error("could not post net.wanted") }
    }

    /// Returns after `duration`, or as soon as the sheet posts net.released, or when the caller
    /// is cancelled.
    func pause(upTo duration: Duration) async {
        let sleep = Task { _ = try? await Task.sleep(for: duration) }
        pausing = sleep
        await withTaskCancellationHandler {
            await sleep.value
        } onCancel: {
            sleep.cancel()
        }
        if pausing == sleep { pausing = nil }
    }
}

/// The app session's `WarpStateStore` (§18.10 step 2, P4): it keeps the stored ConnectID while a
/// share sheet sends under it, or did in the last 2 minutes (`ConnectIDPolicy`).
///
/// Defence in depth: the sheet announces nothing on DNS-SD, so it cannot cause the name conflict
/// after which the session stores a new ConnectID. But a rewrite then would put the app on a new
/// identity at its next launch while the sheet's job was offered under the old one. A conflict
/// that recurs later still rewrites it.
final class SheetAwareStateStore: WarpStateStore {
    private let base: any WarpStateStore
    private let leaseFile: SheetLeaseFile
    private let boot = currentBootID()
    private static let log = Logger(subsystem: "com.streamx3.warptransfer.ios", category: "identity")

    init(base: any WarpStateStore, root: URL) {
        self.base = base
        leaseFile = SheetLeaseFile(root: root)
    }

    func loadConnectID() -> ConnectID? {
        base.loadConnectID()
    }

    func saveConnectID(_ id: ConnectID) {
        let stored = base.loadConnectID()
        guard ConnectIDPolicy.mayReplace(stored: stored?.rawValue, with: id.rawValue, lease: leaseFile.read(),
                                         now: .now, currentBoot: boot) else {
            Self.log.notice("kept the ConnectID: a share sheet sends under it, or did in the last 2 minutes")
            return
        }
        base.saveConnectID(id)
    }

    func nextAnnouncementVariant() -> Bool {
        base.nextAnnouncementVariant()
    }
}
