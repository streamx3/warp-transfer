// SPDX-License-Identifier: MPL-2.0

import Foundation
import OutboxKit
import SwiftUI
import UniformTypeIdentifiers

/// The sheet's state. It stages the shared items into a job in the App Group outbox. On Send, a
/// text or a link to a device it can dial goes out from here (`DirectSend`); everything else, and
/// anything that send cannot confirm, is committed for the app to send. One path per share: a
/// share is committed as new only when the send proved that nothing arrived. Besides the job it
/// persists only a sent-notes record, for the app's conversation view.
@MainActor
@Observable
final class ShareModel {
    enum Phase: Equatable {
        /// The first frame, before anything is read.
        case preparing
        /// The device list is up; staging may still be running.
        case choosing
        /// Send was tapped: finishing staging, committing, then a short wait for the app.
        case committing
        /// Sending a text or a link from the sheet. No Cancel: the share settles either way.
        case sending(device: String)
        case handedOff(Ending)
        case failed(String)
    }

    enum Ending: Equatable {
        /// The app took the job: it is in front, or its text call is still running.
        case claimed
        /// A text went out from the app.
        case sent(device: String)
        /// The app is in front and lists the job, which waits there for its device, or for one
        /// to be chosen (nil). Its card is on screen, so there is no notification.
        case waitingInApp(device: String?)
        /// The app, in its grace period, posted its "Ready to send" notification.
        case notified(device: String?)
        /// Saved; the app sends it once opened. nil: no device chosen.
        case queued(device: String?)
        /// Sent from the sheet, but not confirmed: it may have arrived. Saved in the app, which
        /// sends it again only on a tap.
        case unconfirmed(device: String)
    }

    enum Destination: Hashable {
        /// A ConnectID from peers.json.
        case device(String)
        /// "Choose in Warp Core (dev)".
        case app
    }

    /// The name on the Home Screen, as the app builds it (`Platform.appName`).
    static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Warp Core (dev)"

    struct Thumbnail: Identifiable {
        let id: Int
        let image: CGImage
    }

    static let interruptedMessage = "This share was interrupted. Share it again."
    /// The app's own wording for a text whose call went out (`OutboxCoordinator.sendText`).
    nonisolated static let unconfirmedError = "Not confirmed; it may have arrived."

    static func noSpaceMessage(for kind: ItemKind) -> String {
        kind == .movie
            ? "Not enough free space to hand this video to \(appName)."
            : "Not enough free space to hand this to \(appName)."
    }

    private(set) var phase: Phase = .preparing
    private(set) var peers: [PeerEntry] = []
    var destination: Destination?
    /// The app's presence lease was live when the sheet opened.
    private(set) var appReachable = false
    private(set) var pending: Outbox.PendingSummary?
    /// The message, editable, when only text or a link is shared.
    var text = ""
    private(set) var files: [OutboxJob.File] = []
    private(set) var thumbnails: [Thumbnail] = []
    private(set) var plannedKinds: [ItemKind] = []
    private(set) var stagingDone = false
    private(set) var stagedCount = 0
    private(set) var fraction = 0.0
    private(set) var skipped = 0
    /// After this the share is settled: committed (the job is the app's) or sent from here. No
    /// Cancel, and nothing here may touch the job.
    private(set) var committed = false

    /// Set by the view controller: `completeRequest` and `cancelRequest`.
    @ObservationIgnored var onComplete: (() -> Void)?
    @ObservationIgnored var onCancel: ((any Error) -> Void)?
    /// Set by the view controller: true while a send must not be swiped away.
    @ObservationIgnored var onBusy: ((Bool) -> Void)?

    @ObservationIgnored private let jobID = UUID()
    @ObservationIgnored private var root: URL?
    @ObservationIgnored private var outbox: Outbox?
    @ObservationIgnored private var texts: [String] = []
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var currentLoad: Progress?
    @ObservationIgnored private var thumbnailSlots = 0
    @ObservationIgnored private var thumbnailChain: Task<Void, Never>?
    /// A photo, video, file or link was skipped: text alone is then not what was shared.
    @ObservationIgnored private var skippedAttachment = false
    @ObservationIgnored private var stagingTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private let activity = StagingActivity()
    /// Held from the start of a send from the sheet until the share is settled.
    @ObservationIgnored private let sendActivity = StagingActivity()
    /// Who settles a half-staged job: the staging activity's expiry (it marks the job
    /// interrupted) or a send from the sheet, whose own activity takes over.
    @ObservationIgnored private let stagingOwner = SendSettlement()
    /// The sheet was swiped away during a send: close as soon as the share is settled.
    @ObservationIgnored private var dismissedWhileSending = false

    private static let relativeDates: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    // MARK: Start

    /// Reads the snapshot and starts staging. Called once the sheet is on screen.
    func start(with items: [NSExtensionItem]) {
        guard phase == .preparing, root == nil, !closed else { return }
        Diagnostics.phase("preparing")
        let root: URL
        do {
            root = try AppGroup.root()
        } catch {
            Diagnostics.log.error("app group: \(error.description, privacy: .public)")
            switch error {
            case .notProvisioned: fail("Sharing isn't set up. Open \(Self.appName) once.")
            case .cannotCreate: fail("Couldn't prepare this share.")
            }
            return
        }
        let outbox: Outbox
        do {
            outbox = try Outbox(root: root)
        } catch {
            Diagnostics.log.error("outbox: \(String(describing: error), privacy: .public)")
            fail("Couldn't prepare this share.")
            return
        }
        self.root = root
        self.outbox = outbox
        peers = PeerDirectory(root: root).load()
        appReachable = PresenceFile(root: root).isReachable()
        let summary = outbox.pendingSummary()
        pending = summary.count > 0 ? summary : nil

        let planned = ItemCollector.plan(items)
        plannedKinds = planned.map(\.kind)
        guard !planned.isEmpty else {
            fail("\(Self.appName) can't send this.")
            return
        }
        do {
            try outbox.stage(jobID)
        } catch {
            Diagnostics.log.error("stage: \(String(describing: error), privacy: .public)")
            fail("Couldn't prepare this share.")
            return
        }
        destination = initialDestination()
        setPhase(.choosing)

        let job = jobID
        let owner = stagingOwner
        activity.begin(reason: "Preparing a share") { [self] in
            // Out of time: make sure the half-staged job can never be committed. One rename, so
            // exactly one of this and a commit wins. A send from the sheet settles its share
            // under its own activity instead.
            guard owner.claim(), (try? outbox.markInterrupted(job)) == true else { return }
            Task { @MainActor in stagingInterrupted() }
        }
        startHeartbeat(outbox)
        stagingTask = Task { await stage(planned, outbox: outbox) }
    }

    /// The last-used device, if any; "Choose in Warp Core (dev)" when it is the only row.
    private func initialDestination() -> Destination? {
        if let first = peers.first, first.lastUsedAt != nil, first.lastState != .wrongGroupCode {
            return .device(first.id)
        }
        return peers.isEmpty ? .app : nil
    }

    // MARK: Staging

    private var isStaging: Bool {
        !closed && !stagingDone && (phase == .choosing || phase == .committing)
    }

    private func stage(_ planned: [PlannedItem], outbox: Outbox) async {
        startProgressUpdates(total: planned.count)
        for (index, item) in planned.enumerated() {
            guard isStaging else { return }
            do {
                let result = try await ItemCollector.load(item, into: jobID, outbox: outbox) { currentLoad = $0 }
                currentLoad = nil
                guard isStaging else { return }
                switch result {
                case .file(let file):
                    add(file, outbox: outbox)
                case .text(let text):
                    addText(text)
                }
            } catch let error as OutboxError where error == .notFound(jobID) || error == .interrupted(jobID) {
                // The staging folder has gone: cancelled, or out of time.
                fail(Self.interruptedMessage)
                return
            } catch let error where ItemCollector.isOutOfSpace(error) {
                // Our own check, or the provider's: Photos fetching an iCloud video, say.
                Diagnostics.log.error("item \(index): \(String(describing: error), privacy: .public)")
                fail(Self.noSpaceMessage(for: item.kind))
                return
            } catch {
                currentLoad = nil
                guard isStaging else { return }
                skipped += 1
                if item.kind != .text { skippedAttachment = true }
                Diagnostics.log.error("item \(index) not read: \(String(describing: error), privacy: .public)")
            }
            stagedCount = index + 1
        }
        finishStaging(outbox)
    }

    private func add(_ file: OutboxJob.File, outbox: Outbox) {
        files.append(file)
        Diagnostics.phase("staged \(files.count)")
        guard ItemKind(uti: file.uti) == .image, thumbnailSlots < Thumbnails.maxCount else { return }
        let slot = thumbnailSlots
        thumbnailSlots += 1
        let url = outbox.itemsURL(jobID, in: .staging).appending(path: file.name, directoryHint: .notDirectory)
        // One at a time: clones finish in milliseconds, and six decodes at once could pass the
        // extension's memory limit.
        let previous = thumbnailChain
        thumbnailChain = Task {
            await previous?.value
            guard !closed, let image = await Thumbnails.make(for: url) else { return }
            thumbnails.append(Thumbnail(id: slot, image: image))
            thumbnails.sort { $0.id < $1.id }
        }
    }

    /// Hosts may send a page's title both beside its link and as text of its own: a text already
    /// contained in another is dropped.
    private func addText(_ new: String) {
        let text = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !texts.contains(where: { $0.contains(text) }) else { return }
        texts.removeAll { text.contains($0) }
        texts.append(text)
    }

    private func finishStaging(_ outbox: Outbox) {
        stopProgressUpdates()
        let message = texts.joined(separator: "\n\n")
        if !files.isEmpty, !texts.isEmpty {
            // Text beside files travels as one more file.
            do {
                files.append(try ItemCollector.storeText(message, into: jobID, outbox: outbox))
            } catch let error where ItemCollector.isOutOfSpace(error) {
                fail(Self.noSpaceMessage(for: .text))
                return
            } catch {
                skipped += 1
                Diagnostics.log.error("text file: \(String(describing: error), privacy: .public)")
            }
        } else if files.isEmpty {
            // Only the text is left. Sent alone, a caption would stand for the photo or file that
            // could not be read, and the message editor has no room to say so.
            guard !skippedAttachment else {
                fail("Couldn't read what was shared.")
                return
            }
            text = message
        }
        guard !files.isEmpty || !isBlank(text) else {
            fail("Couldn't read what was shared.")
            return
        }
        stagingDone = true
        fraction = 1
        Diagnostics.phase("staged")
        if phase == .committing {
            Task { await deliver() }
        } else {
            // Nothing is copying now; if the host leaves, a suspended sheet loses nothing.
            activity.end()
        }
    }

    /// Ran out of time while staging (the host went to the background).
    private func stagingInterrupted() {
        guard !committed else { return }
        fail(Self.interruptedMessage)
    }

    private func startHeartbeat(_ outbox: Outbox) {
        let job = jobID
        heartbeatTask = Task {
            // The app's sweep removes a staging folder whose heartbeat is an hour old.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                do {
                    try outbox.heartbeat(job)
                } catch {
                    return   // committed, removed or interrupted: nothing left to keep alive
                }
            }
        }
    }

    private func startProgressUpdates(total: Int) {
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.updateFraction(total: total)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func updateFraction(total: Int) {
        let current = currentLoad?.fractionCompleted ?? 0
        let value = min(1, (Double(stagedCount) + (current.isFinite ? current : 0)) / Double(max(total, 1)))
        if abs(value - fraction) >= 0.005 { fraction = value }
    }

    private func stopProgressUpdates() {
        progressTask?.cancel()
        progressTask = nil
    }

    // MARK: Send

    var canSend: Bool {
        guard phase == .choosing, destination != nil else { return false }
        if stagingDone, isTextShare { return !isBlank(text) }
        return true
    }

    /// Delivers now, or as soon as staging finishes ("Preparing 2 of 3…").
    func send() {
        guard canSend else { return }
        setPhase(.committing)
        if stagingDone { Task { await deliver() } }
    }

    /// Picks the share's one path: sent from here, or committed for the app.
    private func deliver() async {
        guard let root, !committed, !closed, phase == .committing else { return }
        let identity = IdentityFile(root: root).read()
        switch ShareRouting.route(textOnly: files.isEmpty, text: text, peer: chosenPeer, identity: identity) {
        case .queue(let reason):
            Diagnostics.log.notice("route: outbox (\(reason.rawValue, privacy: .public))")
            await commit()
        case .direct(let route):
            guard let identity, let peer = chosenPeer else { return await commit() }
            await sendDirect(route, as: identity, to: peer)
        }
    }

    /// Sends the text from here. Success removes the staged job; a failure that proves nothing
    /// arrived commits it as new, as if the sheet had never tried; anything else commits it as
    /// failed, which the app sends again only on a tap.
    private func sendDirect(_ route: DirectRoute, as identity: AppIdentity, to peer: PeerEntry) async {
        guard let outbox, let root else { return }
        // From here the send settles the staged job; the staging activity must not mark it.
        guard stagingOwner.claim() else { return fail(Self.interruptedMessage) }
        let target = OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)
        let device = deviceName(target) ?? peer.title
        let message = text
        let job = jobID
        let gate = SendGate()
        let settlement = SendSettlement()
        setPhase(.sending(device: device))
        onBusy?(true)
        sendActivity.begin(reason: "Sending a share") { [self] in
            // Out of time mid-send (the host left, the phone locked). Synchronous: the process may
            // be suspended as soon as this returns. The gate first, so that a dial or a call that
            // has not started never starts; the share is then kept for what the send got to.
            guard settlement.claim() else { return }
            let ending = Self.settleExpired(gate.expire(), job: job, message: message, target: target,
                                            device: device, outbox: outbox, root: root)
            Task { @MainActor in sendExpired(ending) }
        }
        // The send's activity holds the time now; the staging one has nothing left to guard.
        activity.end()

        let outcome = await DirectSend.run(text: message, identity: identity, route: route, gate: gate)
        guard settlement.claim() else { return }   // the expiry settled it
        switch outcome {
        case .sent:
            committed = true
            heartbeatTask?.cancel()
            Self.recordSent(job: job, message: message, peer: peer.id, outbox: outbox, root: root)
            end(.sent(device: device))
        case .queue(_, let mayHaveArrived):
            if mayHaveArrived {
                await commit(state: .failed, lastError: Self.unconfirmedError)
            } else {
                await commit()
            }
        }
    }

    /// A text the sheet sent: the staged job goes, and the note is recorded for the app.
    nonisolated private static func recordSent(job: UUID, message: String, peer: String, outbox: Outbox, root: URL) {
        // Before the record: a crash in between loses only the app's copy of the message, and
        // never leaves a staged job to be reported as interrupted.
        do {
            try outbox.remove(job, from: .staging)
        } catch {
            Diagnostics.log.error("remove staged: \(String(describing: error), privacy: .public)")
        }
        do {
            let journal = try SentNotesJournal(root: root)
            if try !journal.record(SentNote(id: job, peer: peer, text: message, sentAt: .now)) {
                Diagnostics.log.notice("sent note not recorded: too many waiting")
            }
        } catch {
            Diagnostics.log.error("sent note: \(String(describing: error), privacy: .public)")
        }
        OutboxSignal.post()
    }

    /// The send's expiry handler, synchronously: keeps the share for what the send got to. A send
    /// whose call never started is committed as new, for the app to send by itself; one whose call
    /// started as failed, which the app sends again only on a tap. Nil if nothing could be saved.
    nonisolated private static func settleExpired(_ outcome: SendGate.Outcome, job: UUID, message: String,
                                                  target: OutboxJob.Target, device: String,
                                                  outbox: Outbox, root: URL) -> Ending? {
        let mayHaveArrived: Bool
        switch outcome {
        case .sent:
            recordSent(job: job, message: message, peer: target.peer, outbox: outbox, root: root)
            return .sent(device: device)
        case .queue(let reason, let arrived):
            Diagnostics.log.notice("expired send: \(reason, privacy: .public); may have arrived: \(arrived, privacy: .public)")
            mayHaveArrived = arrived
        }
        let saved = OutboxJob(id: job, target: target, payload: .text(message), compress: true,
                              lastKnownState: mayHaveArrived ? .failed : .new,
                              lastError: mayHaveArrived ? unconfirmedError : nil)
        do {
            try outbox.writeJob(saved, in: .staging)
            try outbox.commit(job)
        } catch {
            Diagnostics.log.error("expired send: \(String(describing: error), privacy: .public)")
            return nil
        }
        OutboxSignal.post()
        return mayHaveArrived ? .unconfirmed(device: device) : .queued(device: device)
    }

    /// The send's activity ran out and its handler settled the share.
    private func sendExpired(_ ending: Ending?) {
        guard !closed else { return }
        guard let ending else { return fail(Self.interruptedMessage) }
        committed = true
        heartbeatTask?.cancel()
        end(ending)
    }

    /// Writes job.json and commits the job for the app. `state` is new, or failed for a text whose
    /// call from the sheet may have arrived.
    private func commit(state: OutboxJob.State = .new, lastError: String? = nil) async {
        guard let outbox, !committed, !closed, phase == .committing || isSending else { return }
        let peer = chosenPeer
        let job: OutboxJob
        do {
            let payload: OutboxJob.Payload
            if files.isEmpty {
                if SharedText.sendsAsFile(text, acceptsText: peer?.acceptsText ?? true) {
                    payload = .files([try ItemCollector.storeText(text, into: jobID, outbox: outbox)])
                } else {
                    payload = .text(text)
                }
            } else {
                payload = .files(files)
            }
            // HEIC, HEVC and JPEG do not compress; zlib would only cost the phone CPU.
            let mediaOnly = if case .files(let list) = payload { list.allSatisfy { ItemKind(uti: $0.uti).isMedia } } else { false }
            job = OutboxJob(id: jobID,
                            target: peer.map { OutboxJob.Target(peer: $0.id, title: $0.title, address: $0.address) },
                            payload: payload, compress: !mediaOnly, lastKnownState: state, lastError: lastError)
            try outbox.writeJob(job, in: .staging)
            try outbox.commit(jobID)
        } catch {
            Diagnostics.log.error("commit: \(String(describing: error), privacy: .public)")
            if error as? OutboxError == .interrupted(jobID) {
                fail(Self.interruptedMessage)
            } else if ItemCollector.isOutOfSpace(error) {
                fail(Self.noSpaceMessage(for: .text))
            } else {
                fail("Couldn't hand this to \(Self.appName).")
            }
            return
        }
        committed = true
        heartbeatTask?.cancel()
        // The activity, if staging still held it, is kept until the hand-off ends (`end`): with
        // the host in the background, the sheet could be suspended before posting its notice.
        let committedAt = Date.now
        OutboxSignal.post()
        Diagnostics.phase("committed")
        if state == .failed, let device = deviceName(job.target) {
            // The app does not send a failed text by itself, so there is nothing to wait for.
            guard await notice(job, outbox: outbox) else { return end(.claimed) }
            return end(.unconfirmed(device: device))
        }
        await handOff(job, outbox: outbox, committedAt: committedAt)
    }

    /// Tells the sheet's last screen apart: taken or sent by the app, listed by the app in front,
    /// announced by the app's notification, or waiting for the app to be opened.
    private func handOff(_ job: OutboxJob, outbox: Outbox, committedAt: Date) async {
        let device = deviceName(job.target)
        // Read again: the app may have come or gone since the sheet opened. A lease that ran out
        // (a frozen or killed app) counts as not there.
        let presence = root.flatMap { PresenceFile(root: $0).read() }
        let phase = presence.flatMap { $0.isReachable(now: .now) ? $0.phase : nil }
        Diagnostics.log.notice("app at commit: \(phase?.rawValue ?? "not reachable", privacy: .public)")
        guard let phase else { return await queue(job, outbox: outbox) }

        if case .text = job.payload, let device {
            switch await waitForText(outbox, phase: phase) {
            case .sent: return end(.sent(device: device))
            // Its call is still running, or it went as a file that waits for Accept.
            case .sending: return end(.claimed)
            case .waiting: break
            }
        } else if device != nil || phase == .grace {
            // In front, the app never takes a job without a device: no wait for that.
            switch await waitForApp(outbox) {
            case .claimed: return end(.claimed)
            case .noticed: return end(.notified(device: device))
            case .neither: break
            }
        }
        if phase == .foreground {
            // Not claimed: the device is offline, the app is busy with another share, or a device
            // has to be chosen. The app lists the job at once; a notification would only drop a
            // banner over it. Unless the app died in front: its lease then says foreground for up
            // to a minute. The app renews it on the signal, so a lease not renewed since the
            // commit means nobody is there, and the sheet posts its own notification.
            guard await waitForRenewedLease(since: committedAt) else { return await queue(job, outbox: outbox) }
            return end(.waitingInApp(device: device))
        }
        if outbox.isNoticed(jobID) { return end(.notified(device: device)) }
        await queue(job, outbox: outbox)
    }

    /// The app is not there to act: the sheet posts its own notification, if the app has not.
    private func queue(_ job: OutboxJob, outbox: Outbox) async {
        guard await notice(job, outbox: outbox) else { return end(.claimed) }
        end(.queued(device: deviceName(job.target)))
    }

    /// Posts the job's notification unless the app has. False if the app took the job meanwhile.
    private func notice(_ job: OutboxJob, outbox: Outbox) async -> Bool {
        guard !outbox.isNoticed(jobID) else { return true }
        await ShareNotice.post(job: jobID, summary: noticeSummary(for: job), device: deviceName(job.target))
        // The app may have sent the job, and withdrawn its notification, while this one was
        // on its way. The app removes the job before it withdraws, so whichever comes last
        // removes the notification.
        if !isPending(outbox) {
            ShareNotice.withdraw(job: jobID)
            return false
        }
        return true
    }

    /// In ready/ or sending/. ready/ is read again after sending/: a requeue between the first
    /// two reads would otherwise look like a job that has gone.
    private func isPending(_ outbox: Outbox) -> Bool {
        let ready = outbox.jobURL(jobID, in: .ready)
        return exists(ready) || exists(outbox.jobURL(jobID, in: .sending)) || exists(ready)
    }

    /// Up to 1 s for presence.json to be written at or after `committedAt`, which the app does on
    /// the signal while it is in front. Dates are stored to the second.
    private func waitForRenewedLease(since committedAt: Date) async -> Bool {
        guard let root else { return false }
        let since = Date(timeIntervalSince1970: committedAt.timeIntervalSince1970.rounded(.down))
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            if let presence = PresenceFile(root: root).read(), presence.updatedAt >= since { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private enum AppAnswer { case claimed, noticed, neither }

    /// Up to 1 s for the app to take the job out of ready/ or, in its grace period, to post its
    /// "Ready to send" notification.
    private func waitForApp(_ outbox: Outbox) async -> AppAnswer {
        let ready = outbox.jobURL(jobID, in: .ready)
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            // Claimed first: a noticed job keeps its marker when the app claims it later.
            if !exists(ready) { return .claimed }
            if outbox.isNoticed(jobID) { return .noticed }
            if ContinuousClock.now >= deadline { return .neither }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private enum TextOutcome { case sent, sending, waiting }

    /// Up to 3 s for the app to send a text: the job leaves ready/ and sending/. Still in sending/
    /// at the deadline, it is the app's: its call has a 10 s deadline, and a text that goes as a
    /// file waits for Accept. Still in ready/, or back there as failed, it waits. In its grace
    /// period the app posts the notification for a failed text: until the deadline, the sheet
    /// waits for its marker rather than post a second one.
    private func waitForText(_ outbox: Outbox, phase: Presence.Phase) async -> TextOutcome {
        let ready = outbox.jobURL(jobID, in: .ready)
        let sending = outbox.jobURL(jobID, in: .sending)
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            if !exists(ready) {
                if exists(sending) {
                    if ContinuousClock.now >= deadline { return .sending }
                } else if !exists(ready) {
                    // ready/, sending/, ready/ again: a requeue between two reads is not "gone".
                    return .sent
                }
            } else if (try? outbox.readJob(jobID, in: .ready))?.lastKnownState == .failed {
                if phase != .grace || outbox.isNoticed(jobID) { return .waiting }
            }
            if ContinuousClock.now >= deadline { return .waiting }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func end(_ ending: Ending) {
        setPhase(.handedOff(ending))
        // The hand-off is over, notice posted or not: a suspended sheet loses nothing now.
        activity.end()
        sendActivity.end()
        onBusy?(false)
        if dismissedWhileSending { return done() }
        switch ending {
        case .claimed, .sent, .waitingInApp:
            // Long enough to read, then out of the way.
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                done()
            }
        case .notified, .queued, .unconfirmed:
            break   // waits for Done
        }
    }

    // MARK: Closing

    var canCancel: Bool {
        !committed && !closed && (phase == .preparing || phase == .choosing || phase == .committing)
    }

    /// Cancel: the staging folder goes, nothing is queued. Not during a send, which settles the
    /// staged job itself.
    func cancel() {
        guard !committed else { return done() }
        guard !closed, !isSending else { return }
        closed = true
        stagingTask?.cancel()
        currentLoad?.cancel()
        stopTasks()
        if let outbox { _ = try? outbox.remove(jobID, from: .staging) }
        activity.end()
        Diagnostics.phase("cancelled")
        onCancel?(CocoaError(.userCancelled))
    }

    /// The sheet went away without Cancel or Done (swiped down). A committed job is the app's
    /// now; anything else is removed as on Cancel. A send is never cut short: the share still
    /// settles, and then the sheet closes.
    func sheetDismissed() {
        guard !closed else { return }
        if isSending {
            dismissedWhileSending = true
            return
        }
        if committed { done() } else { cancel() }
    }

    /// Done on an end screen.
    func done() {
        guard !closed else { return }
        closed = true
        stopTasks()
        activity.end()
        sendActivity.end()
        Diagnostics.phase("closed")
        if case .failed(let message) = phase {
            onCancel?(ShareFailure(message: message))
        } else {
            onComplete?()
        }
    }

    private func fail(_ message: String) {
        guard !closed else { return }
        if case .failed = phase { return }   // keep the first reason
        currentLoad?.cancel()
        stopTasks()
        if !committed, let outbox { _ = try? outbox.remove(jobID, from: .staging) }
        activity.end()
        sendActivity.end()
        onBusy?(false)
        Diagnostics.log.notice("failed: \(message, privacy: .public)")
        setPhase(.failed(message))
        if dismissedWhileSending { done() }
    }

    private func stopTasks() {
        heartbeatTask?.cancel()
        stopProgressUpdates()
    }

    private var isSending: Bool {
        if case .sending = phase { true } else { false }
    }

    // MARK: For the view

    var isTextShare: Bool {
        stagingDone ? files.isEmpty : plannedKinds.allSatisfy { $0 == .text || $0 == .link }
    }

    var isLink: Bool { plannedKinds == [.link] }

    var chosenPeer: PeerEntry? {
        guard case .device(let id) = destination else { return nil }
        return peers.first { $0.id == id }
    }

    /// The text goes as "Shared text.txt", which needs an Accept: it is long, or the chosen
    /// device does not take messages. Decided again whenever the device changes.
    var textGoesAsFile: Bool {
        guard isTextShare, stagingDone, destination != nil else { return false }
        return SharedText.sendsAsFile(text, acceptsText: chosenPeer?.acceptsText ?? true)
    }

    /// "3 photos · 9.6 MB", "Video · 2.0 GB", "report.pdf · 1.2 MB". Sizes once staging is done.
    var title: String {
        if stagingDone {
            let kinds = files.map { ItemKind(uti: $0.uti) }
            let size = files.reduce(UInt64(0)) { $0 &+ $1.bytes }
            return Self.describe(kinds, name: files.count == 1 ? files[0].name : nil) + " · " + Self.byteText(size)
        }
        // Text beside files becomes one more file.
        let others = plannedKinds.filter { $0 != .text && $0 != .link }
        return Self.describe(others + (others.count < plannedKinds.count ? [.file] : []), name: nil)
    }

    /// "Preparing 2 of 3…", "Getting video… 37%", or nil when nothing is in progress.
    var statusLine: String? {
        if phase == .committing, stagingDone { return committed ? nil : "Saving…" }
        guard isStaging else { return nil }
        let total = plannedKinds.count
        if total == 1 {
            let percent = Int((fraction * 100).rounded(.down))
            return plannedKinds[0] == .movie ? "Getting video… \(percent)%" : "Preparing… \(percent)%"
        }
        return "Preparing \(min(stagedCount + 1, total)) of \(total)…"
    }

    var skippedLine: String? {
        switch skipped {
        case 0: nil
        case 1: "1 item couldn't be read."
        default: "\(skipped) items couldn't be read."
        }
    }

    /// "2 shares (1.1 GB) waiting in Warp Core (dev)"
    var pendingLine: String? {
        guard let pending, pending.count > 0 else { return nil }
        let size = Self.byteText(pending.bytes)
        return pending.count == 1
            ? "1 share (\(size)) waiting in \(Self.appName)"
            : "\(pending.count) shares (\(size)) waiting in \(Self.appName)"
    }

    /// The device's host name, when it says something its title does not. Upstream's title is its
    /// user's full name, the same for every machine that user has.
    static func host(of peer: PeerEntry) -> String? {
        guard let host = peer.shownHost?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty,
              host.caseInsensitiveCompare(peer.title) != .orderedSame else { return nil }
        return host
    }

    /// The line under the device's title: which machine it is and what kind ("thinkbook · Linux"),
    /// as the app rendered it; from a file written before device types, the host name alone.
    static func machine(of peer: PeerEntry) -> String? {
        if let machine = peer.machine { return machine.isEmpty ? nil : machine }
        return host(of: peer)
    }

    /// How the sheet's sentences and notification name a job's device: by host name, which says
    /// which machine it is, else by its title.
    func deviceName(_ target: OutboxJob.Target?) -> String? {
        guard let target else { return nil }
        if let peer = peers.first(where: { $0.id == target.peer }), let host = Self.host(of: peer) { return host }
        return target.title
    }

    /// "Online" only when the app is reachable and saw the device online; otherwise when it was
    /// last seen. The list is a snapshot, so it never claims more than that.
    func status(of peer: PeerEntry) -> (text: String, isOnline: Bool) {
        if peer.lastState == .wrongGroupCode { return ("Different group code", false) }
        if appReachable, peer.lastState == .online { return ("Online", true) }
        guard let seen = peer.lastOnlineAt else { return ("Not seen yet", false) }
        let now = Date.now
        if now.timeIntervalSince(seen) < 60 { return ("Seen just now", false) }
        return ("Seen \(Self.relativeDates.localizedString(for: seen, relativeTo: now))", false)
    }

    private func noticeSummary(for job: OutboxJob) -> String {
        switch job.payload {
        case .text:
            return isLink ? "Link" : "Message"
        case .files(let list):
            return Self.describe(list.map { ItemKind(uti: $0.uti) }, name: list.count == 1 ? list[0].name : nil)
        }
    }

    /// "Photo", "3 photos", "Video", "1 photo, 2 videos", "report.pdf", "3 files", "5 items".
    static func describe(_ kinds: [ItemKind], name: String?) -> String {
        let photos = kinds.count { $0 == .image }
        let videos = kinds.count { $0 == .movie }
        if photos + videos == kinds.count, !kinds.isEmpty {
            switch (photos, videos) {
            case (1, 0): return "Photo"
            case (_, 0): return "\(photos) photos"
            case (0, 1): return "Video"
            case (0, _): return "\(videos) videos"
            default: return "\(counted(photos, "photo")), \(counted(videos, "video"))"
            }
        }
        if kinds.count == 1 { return name ?? "File" }
        return photos + videos == 0 ? "\(kinds.count) files" : "\(kinds.count) items"
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    static func byteText(_ bytes: UInt64) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .file))
    }

    // MARK: Details

    private func setPhase(_ new: Phase) {
        phase = new
        let name = switch new {
        case .preparing: "preparing"
        case .choosing: "choosing"
        case .committing: "committing"
        case .sending: "sending"
        case .handedOff(.claimed): "handed off: claimed"
        case .handedOff(.sent): "handed off: sent"
        case .handedOff(.waitingInApp): "handed off: waiting in the app"
        case .handedOff(.notified): "handed off: notified"
        case .handedOff(.queued): "handed off: queued"
        case .handedOff(.unconfirmed): "handed off: unconfirmed"
        case .failed: "failed"
        }
        Diagnostics.phase(name)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Handed to `cancelRequest` when the share could not be queued.
struct ShareFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
