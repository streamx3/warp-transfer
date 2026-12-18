// SPDX-License-Identifier: MPL-2.0

import Foundation
import os
import OutboxKit
import SheetSend
import SwiftUI
import WarpCore
import UniformTypeIdentifiers

/// The sheet's state. It stages the shared items into a job in the App Group outbox. On Send, a
/// text or a link to a device it can dial goes out from here (`DirectSend`), and so does a share of
/// files small enough to be pulled in about 20 s while the app is not running (`FileSend`);
/// everything else, and anything those sends cannot confirm, is committed for the app to send.
/// One path per share: a share goes to the app as new only when the send proved that nothing
/// arrived, and anything that may have arrived waits there for a tap. Besides the job it persists
/// only the sent-notes and sent-files records, for the app.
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
        /// Files from the sheet: checking the device, binding, registering, offering. Cancel drops
        /// the share.
        case connecting(device: String)
        /// Files from the sheet: the device asks, and has not accepted within a second. Cancel
        /// drops the share. Not swiped away: the sheet keeps the share until it is sent.
        case awaitingAccept(device: String, since: Date)
        /// The sheet keeps the share and tries again by itself: "Looking for thinkbook…",
        /// "Waiting for Wi-Fi…", "Waiting for Warp Transfer to finish…". Cancel drops the share.
        case retrying(device: String, message: String)
        /// Files: the pull reached the device but did not finish. "Try Again" offers it again from
        /// the sheet; Done drops it.
        case notSent(device: String, message: String)
        /// Files from the sheet: the device pulls. Stop keeps the share for a tap. `finishing`: every
        /// piece is out, and the device has yet to confirm it has them.
        case pulling(device: String, bytes: UInt64, total: UInt64, bytesPerSecond: Double, finishing: Bool)
        /// Files from the sheet: settled. The offer is being withdrawn, the share saved for the app or
        /// tidied up; nothing on screen can change it now, so there is no Cancel, Stop or Continue.
        case settling(device: String)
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
        /// Files: the device declined them. Nothing is kept.
        case declined(device: String)
        /// Files: the offer was withdrawn before an Accept (the host left, the app wanted its
        /// network); the app offers it again by itself.
        case notAccepted(device: String)
        /// Files: "Continue in Warp Transfer", or the sheet swiped away, while the device asked.
        case continuedInApp(device: String)
        /// Files: the pull was cut before every piece went out. Saved for a tap.
        case notCompleted(device: String)
        /// Files: Stop during the pull. Saved for a tap.
        case stopped(device: String)
        /// The sheet was left before the share was sent, with "Finish in Warp Transfer" off: the
        /// share is dropped, and a notification says so.
        case dropped(device: String)
    }

    /// What the host app does, forwarded by the view controller.
    enum HostEvent: String {
        case willResignActive = "will resign active"
        case didEnterBackground = "did enter background"
        case willEnterForeground = "will enter foreground"
        case didBecomeActive = "did become active"

        var watched: HostWatch.Event {
            switch self {
            case .willResignActive: .willResignActive
            case .didEnterBackground: .didEnterBackground
            case .willEnterForeground: .willEnterForeground
            case .didBecomeActive: .didBecomeActive
            }
        }
    }

    enum Destination: Hashable {
        /// A ConnectID from peers.json.
        case device(String)
        /// "Choose in Warp Transfer".
        case app
    }

    /// The name on the Home Screen, as the app builds it (`Platform.appName`).
    static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Warp Transfer"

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
    /// The send of files from the sheet, while it runs.
    @ObservationIgnored private var fileSend: FileSend?
    /// The notification for the send of files, posted once by whichever path gets there first.
    @ObservationIgnored private var fileNotice: FileNotice?
    /// The host app, as its events tell: a share of files starts from the sheet only while it is
    /// active, and a running one hands off when it leaves.
    @ObservationIgnored private var host = HostWatch()
    /// Stop was tapped: the pull is being cut (at most `DirectFileLimits.cancelRPC`).
    private(set) var stoppingFiles = false
    /// The sheet waits for the app to leave the network (`askAppToLeave`).
    @ObservationIgnored private var askingApp = false
    /// The app posted app.left-network while the sheet waited.
    @ObservationIgnored private var appLeftNetwork = false
    /// Cancel was tapped while the sheet waited.
    @ObservationIgnored private var cancelledWhileAsking = false
    /// Held from the start of that wait until the share is handed off or settled (`end`), or a
    /// send's own activity takes over: the staging one may have ended at once when staging
    /// finished before Send, and without time a sheet may be suspended with the share neither
    /// committed nor sent.
    @ObservationIgnored private let askActivity = StagingActivity()
    /// Files: the share the sheet keeps between attempts, and who settles it (`FileAttempts`).
    @ObservationIgnored private let attempts = FileAttempts()
    /// The host went to the background (or the sheet's time ran out) since the send began.
    @ObservationIgnored private let leaving = LeaveFlag()
    /// The sheet settles the staged share from now on (`beginKeeping`).
    @ObservationIgnored private var keeping = false
    /// Cancel was tapped while the sheet waited to try again.
    @ObservationIgnored private var retryCancelled = false
    /// "Try Again" was tapped.
    @ObservationIgnored private var tryAgainTapped = false
    /// Wi-Fi or wired Ethernet (owner, 2026-12-11): the sheet does not dial while it is down.
    @ObservationIgnored private let localNetwork = LocalNetworkWatch()
    /// Automatic resends of this share after a pull cut by the network
    /// (`FileSendEnding.maxAutoResends`).
    @ObservationIgnored private var autoResends = 0
    /// "Send from Warp Transfer" was tapped and the app is being opened.
    private(set) var openingApp = false
    /// The app opened for this share: the share is the app's from now on (`appOpened`).
    private var appRequested = false
    /// Opening the app failed: the button is not offered again.
    private(set) var appOpenFailed = false
    /// Set at the tap, cleared if opening fails: leaving the sheet meanwhile (opening the app sends
    /// the host to the background) gives the share to the app instead of dropping it.
    @ObservationIgnored private let toApp = LeaveFlag()
    /// Set once the app opened: any settlement of the running send gives the share to the app.
    @ObservationIgnored private let appChosen = LeaveFlag()
    /// Held while the app is being opened from the confirm screen, when nothing else holds the time.
    @ObservationIgnored private let openActivity = StagingActivity()
    /// Set by the view controller: a UIApplication is in the responder chain.
    var canOpenApp = false
    /// Set by the view controller: opens a URL through the host's UIApplication.
    @ObservationIgnored var openApp: ((URL, @escaping @Sendable (Bool) -> Void) -> Void)?
    /// `historyRate` per device, network and compression; nil inside when the history has nothing.
    @ObservationIgnored private var linkRates: [String: Double?] = [:]
    /// The link history's samples, read once.
    @ObservationIgnored private var linkSamples: [LinkSample]?
    /// "Looking for <device>…" first showed then, with only attempts in between.
    @ObservationIgnored private var lookingSince: Date?
    /// "Looking for <device>…" has been on screen for `lookingOffer`: the button is offered.
    private(set) var lookedLong = false
    /// The chosen device's address from "<hostname>.local" (`lookUpAddress`), when it differs from
    /// the stored one: tried next, with the stored ports.
    @ObservationIgnored private var resolvedAddress: (peer: String, address: String)?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    static let lookingOffer: Duration = .seconds(10)
    /// A pull reached the device in an earlier attempt: the job as `SheetPolicy` left it, which the
    /// app sends again only on a tap if the share is saved for it.
    private var reachedJob: OutboxJob? {
        get { reached.withLock { $0 } }
        set { reached.withLock { $0 = newValue } }
    }
    /// `reachedJob`, also for the expiry handler.
    @ObservationIgnored private let reached = OSAllocatedUnfairLock<OutboxJob?>(initialState: nil)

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
        // What this and earlier sheets sent or queued counts as use until the app imports it:
        // only the app writes peers.json, and it may not have run for weeks.
        peers = PeerDirectory(root: root).load(pendingUses: PeerDirectory.pendingUses(outbox: outbox))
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

    /// The last-used device, if any; "Choose in Warp Transfer" when it is the only row.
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
        // "Send from Warp Transfer" on the confirm screen: the app has opened.
        if appRequested { return await commit() }
        // "Choose in Warp Transfer" with `chooseOpensApp`, now that the share is staged: the app
        // opens with it. If it cannot, the share is saved for the app as without the switch.
        if Self.chooseOpensApp, destination == .app, await openAppToChoose() {
            await commit()
            openActivity.end()
            return
        }
        let identity = IdentityFile(root: root).read()
        if !files.isEmpty { return await deliverFiles(root: root) }
        switch ShareRouting.route(textOnly: files.isEmpty, text: text, peer: chosenPeer, identity: identity) {
        case .queue(let reason):
            switch ShareRouting.sheetAction(for: reason, chosen: chosenPeer != nil, appPhase: nil) {
            case .sendAsFile:
                // Long, or a device that does not take texts: from the sheet as "Shared text.txt",
                // with the rules for files.
                Diagnostics.log.notice("route: text as a file from the sheet")
                guard let outbox else { return }
                do {
                    files = [try ItemCollector.storeText(text, into: jobID, outbox: outbox)]
                } catch let error where ItemCollector.isOutOfSpace(error) {
                    return fail(Self.noSpaceMessage(for: .text))
                } catch {
                    Diagnostics.log.error("text file: \(String(describing: error), privacy: .public)")
                    return fail("Couldn't prepare this share.")
                }
                return await deliverFiles(root: root)
            case .lookForDevice:
                // No route yet: looked for like a device that does not answer, from the sheet. The
                // first-run cases (no identity, Local Network) still go to the app.
                if let identity, identity.localNetwork == .allowed, let peer = chosenPeer {
                    Diagnostics.log.notice("route: no route yet, looking from the sheet")
                    await sendDirect(nil, as: identity, to: peer)
                } else {
                    Diagnostics.log.notice("route: outbox (no route, first run)")
                    await commit()
                }
            case .toApp, .waitForApp:
                Diagnostics.log.notice("route: outbox (\(reason.rawValue, privacy: .public))")
                await commit()
            }
        case .direct(let route):
            guard let identity, let peer = chosenPeer else { return await commit() }
            await sendDirect(route, as: identity, to: peer)
        }
    }

    /// Files: the sheet keeps the share until it is sent, the user cancels, or the user leaves the
    /// sheet (owner's rule, 2026-12-10). While it is on screen it never hands the share to the
    /// app: it waits for another sheet or a busy app, and tries a device that does not answer, or
    /// that it has no route for yet, again by itself. Only "Send from Warp Transfer" and what it
    /// cannot handle go to the app: "Choose in Warp
    /// Transfer", the first-run cases (no identity, Local Network, no ports) and an app in front
    /// (an iPad). Each pass reads every input fresh: the app may have come or gone, and another
    /// sheet may be sending.
    private func deliverFiles(root: URL) async {
        localNetwork.start()
        // Its first answer comes asynchronously; until then the local network counts as down.
        await localNetwork.firstAnswer()
        while !closed, !committed, !attempts.isOver {
            if appRequested {
                // "Send from Warp Transfer": the app has opened.
                guard attempts.finish() else { return }
                return await commitToApp()
            }
            if !localNetwork.isUp {
                // No Wi-Fi or wired network: nothing is dialled (not over cellular or a VPN), and
                // the next attempt starts the moment it is back.
                Diagnostics.log.notice("route files: no local network, waiting for it")
                let network = localNetwork
                guard await waitInSheet(message: Self.waitingForWiFi, every: .seconds(86_400),
                                        until: { network.isUp }) else { return }
                continue
            }
            refreshPeers()
            var identity = IdentityFile(root: root).read()
            var presence = PresenceFile(root: root).read()
            var route = fileRoute(root: root, identity: identity, presence: presence)
            if ShareRouting.asksAppToLeave(route: route, presence: presence,
                                           routeWithoutApp: fileRoute(root: root, identity: identity, presence: nil),
                                           hostActive: host.mayStartFileSend),
               chosenPeer != nil {
                guard await askAppToLeave(device: chosenDevice) else { return }
                // Swiped away or left meanwhile: rule A.
                if dismissedWhileSending || host.inBackground {
                    guard attempts.finish() else { return }
                    return await leaveKept()
                }
                identity = IdentityFile(root: root).read()
                presence = PresenceFile(root: root).read()
                route = fileRoute(root: root, identity: identity, presence: presence)
            }
            if appRequested { continue }
            let reachable = presence?.phase
            switch route {
            case .queue(let reason) where ShareRouting.sheetAction(for: reason, chosen: chosenPeer != nil,
                                                                   appPhase: reachable) == .waitForApp:
                // Another sheet holds the ports, or the app stays (busy) or did not answer in time.
                Diagnostics.log.notice("route files: waiting in the sheet (\(String(describing: route), privacy: .public))")
                guard await waitInSheet(message: "Waiting for \(Self.appName) to finish…",
                                        every: DirectFileLimits.waitForAppEvery) else { return }
            case .queue(let reason) where ShareRouting.sheetAction(for: reason, chosen: chosenPeer != nil,
                                                                   appPhase: reachable) == .lookForDevice:
                // The app has not seen the device in a way the sheet can use: looked for like a device
                // that does not answer; peers.json is read again on each pass.
                Diagnostics.log.notice("route files: no route yet, looking from the sheet")
                guard await waitInSheet(message: "Looking for \(chosenDevice)…",
                                        every: DirectFileLimits.retryEvery) else { return }
            case .queue(let reason):
                Diagnostics.log.notice("route files: outbox (\(reason.rawValue, privacy: .public))")
                guard attempts.finish() else { return }
                return await commit()
            case .directFiles(let fileRoute):
                guard let identity, let peer = chosenPeer else {
                    guard attempts.finish() else { return }
                    return await commit()
                }
                guard await sendFiles(withResolved(fileRoute, peer: peer.id), as: identity, to: peer) else { return }
            }
        }
    }

    /// peers.json read again before each attempt: the app may have learnt the device's new
    /// address since the sheet opened (in its grace period, or in front on an iPad). The sheet
    /// cannot browse for it itself. Kept as it was if the chosen device is no longer listed.
    private func refreshPeers() {
        guard let root, let outbox, case .device(let id) = destination else { return }
        let fresh = PeerDirectory(root: root).load(pendingUses: PeerDirectory.pendingUses(outbox: outbox))
        guard fresh != peers, fresh.contains(where: { $0.id == id }) else { return }
        peers = fresh
    }

    /// The chosen device's name, for the screens.
    private var chosenDevice: String {
        guard let peer = chosenPeer else { return "" }
        return deviceName(OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)) ?? peer.title
    }

    /// Once per share of files, before its first attempt or wait: from now on the sheet settles the
    /// staged job, under its own expiring activity. The expiry (the user left, and the time ran
    /// out) settles it at once by rule A: the running attempt's share kept for the app, as before,
    /// with the setting on, otherwise dropped with a notification. False if staging was
    /// interrupted first.
    private func beginKeeping() -> Bool {
        if keeping { return true }
        guard let outbox, let peer = chosenPeer else { return false }
        guard stagingOwner.claim() else {
            fail(Self.interruptedMessage)
            return false
        }
        keeping = true
        let device = chosenDevice
        let target = OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)
        let job = OutboxJob(id: jobID, target: target, payload: .files(files), compress: !Self.isMediaOnly(files))
        let notice = FileNotice(job: jobID, summary: noticeSummary(for: job), items: files.count, device: device,
                                appName: Self.appName)
        fileNotice = notice
        let attempts = self.attempts
        let leaving = self.leaving
        let earlier = self.reached
        let toApp = self.toApp
        sendActivity.begin(reason: "Sending a share") { [self] in
            // Out of time (the host left, the phone locked). Synchronous: the process may be
            // suspended as soon as this returns, and must not hold the app's ports then. The
            // notification goes now too, or it may never go.
            leaving.set()
            let (claimed, send) = attempts.expire()
            guard claimed else { return }
            if let send {
                let result = Self.settleExpiredFiles(send)
                if result.placement == .restaged {
                    let reached: OutboxJob? = if case .reached = result.outcome { result.job } else {
                        earlier.withLock { $0 }
                    }
                    let ending = Self.settleLeftNow(job: job, reached: reached, device: device, outbox: outbox,
                                                    notice: notice, toApp: toApp.isSet)
                    Task { @MainActor in sendExpired(ending) }
                } else {
                    Self.postNoticeNow(for: result, notice)
                    Task { @MainActor in await filesEnded(result, device: device) }
                }
            } else {
                let ending = Self.settleLeftNow(job: job, reached: earlier.withLock { $0 }, device: device,
                                                outbox: outbox, notice: notice, toApp: toApp.isSet)
                Task { @MainActor in sendExpired(ending) }
            }
        }
        // The send's activity holds the time now; the staging one has nothing left to guard.
        activity.end()
        askActivity.end()
        return true
    }

    /// The sheet waits `interval` with `message` on screen (Cancel drops the share), then the
    /// caller tries again. False if the share ended meanwhile: cancelled, the user left (rule A:
    /// `leaveKept`), or settled elsewhere (the expiry, a hand-off that could not wait).
    /// `until`: the wait also ends (true) as soon as it holds. Without it, the wait also ends
    /// when the local network goes down, so that the caller waits for it instead.
    private func waitInSheet(message: String, every interval: Duration,
                             until ready: (() -> Bool)? = nil) async -> Bool {
        guard beginKeeping() else { return false }
        let device = chosenDevice
        let waiting = Phase.retrying(device: device, message: message)
        if phase != waiting { setPhase(waiting) }
        onBusy?(true)
        let deadline = ContinuousClock.now + interval
        while true {
            if closed || attempts.isOver { return false }
            if retryCancelled {
                guard attempts.finish() else { return false }
                dropCancelled()
                return false
            }
            if appRequested {
                guard attempts.finish() else { return false }
                await commitToApp()
                return false
            }
            if host.inBackground || dismissedWhileSending {
                guard attempts.finish() else { return false }
                await leaveKept()
                return false
            }
            if ContinuousClock.now >= deadline { return true }
            if let ready {
                if ready() { return true }
            } else if !localNetwork.isUp {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    static let waitingForWiFi = "Waiting for Wi-Fi…"

    /// Before a share whose pull reached the device is offered again (automatically or on Try
    /// Again): only the top-level items the device did not have complete when it was cut
    /// (`FileSendEnding.remainingFiles`), as upstream keeps the ones it finished. True if
    /// something is left to send; false once every item is complete, which ends the share as
    /// sent.
    private func keepUnfinished(after result: FileSend.Result, peer: PeerEntry, device: String) -> Bool {
        guard case .reached = result.outcome else { return true }
        let keeps = FileSendEnding.receiverKeepsCompletedItems(kind: peer.kind,
                                                               keepsFinished: peer.keepsFinishedItems == true)
        let remaining = FileSendEnding.remainingFiles(files, pulledBytes: result.pulledBytes, keepsCompleted: keeps,
                                                      compressed: result.job.compress)
        Diagnostics.log.notice("""
            files: \(result.pulledBytes) bytes pulled before the cut; \(remaining.count) of \(self.files.count) \
            item(s) to send again (receiver keeps finished items: \(keeps), zlib offered: \(result.job.compress))
            """)
        guard !remaining.isEmpty else {
            guard attempts.finish() else { return false }
            if let outbox { _ = try? outbox.remove(jobID, from: .staging) }
            settled(device: device)
            end(.sent(device: device))
            return false
        }
        files = remaining
        return true
    }

    /// The pull reached the device and did not finish: "Try Again" offers it again from the sheet
    /// (under a new key; the device may keep a partial or a "name (1)" copy, which the user
    /// accepts by asking), Done drops it. Never again by itself. True on Try Again.
    private func offerTryAgain(message: String) async -> Bool {
        tryAgainTapped = false
        setPhase(.notSent(device: chosenDevice, message: message))
        onBusy?(false)
        while true {
            if closed || attempts.isOver { return false }
            if tryAgainTapped { return true }
            if appRequested {
                guard attempts.finish() else { return false }
                await commitToApp()
                return false
            }
            if host.inBackground {
                guard attempts.finish() else { return false }
                await leaveKept()
                return false
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// "Try Again" on `notSent`.
    func tryAgain() {
        guard case .notSent = phase else { return }
        tryAgainTapped = true
    }

    /// Cancel while the sheet waited to try again: the share is dropped.
    private func dropCancelled() {
        Diagnostics.log.notice("files: cancelled while waiting to try again")
        if let outbox { _ = try? outbox.remove(jobID, from: .staging) }
        closeDiscarded()
    }

    /// Rule A for a share the sheet keeps (the caller has claimed it): the user left the sheet
    /// before it was sent. Saved for the app with "Finish in Warp Transfer" on, otherwise dropped
    /// with a notification that says so.
    private func leaveKept() async {
        guard let outbox, let peer = chosenPeer else { return }
        leaving.set()
        // Nothing reached the device: exactly the hand-off of a share committed at Send.
        if SheetSettings.finishesInApp() || toApp.isSet, reachedJob == nil { return await commit() }
        let device = chosenDevice
        let target = OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)
        let job = OutboxJob(id: jobID, target: target, payload: .files(files), compress: !Self.isMediaOnly(files))
        let ending = Self.settleLeftNow(job: job, reached: reachedJob, device: device, outbox: outbox,
                                        notice: fileNotice, toApp: toApp.isSet)
        sendExpired(ending)
    }

    /// "Send from Warp Transfer" while the sheet keeps the share (the caller has claimed it): the
    /// share in staging/ is committed for the app, as `SheetPolicy` left it if a pull reached the
    /// device (sent again only on a tap), and the sheet closes.
    private func commitToApp() async {
        guard let reached = reachedJob, let outbox else { return await commit() }
        do {
            try outbox.writeJob(reached, in: .staging)
            try outbox.commit(jobID)
        } catch {
            Diagnostics.log.error("to the app: \(String(describing: error), privacy: .public)")
            return fail("Couldn't hand this to \(Self.appName).")
        }
        committed = true
        heartbeatTask?.cancel()
        OutboxSignal.post()
        Diagnostics.phase("committed")
        done()
    }

    /// Rule A, synchronously (an expiry handler, a hand-off that cannot wait): the share kept in
    /// staging/ is committed for the app if "Finish in Warp Transfer" is on (as before 2026-12-10:
    /// new, or as `SheetPolicy` left it if a pull reached the device, which the app sends again
    /// only on a tap), or removed, with an informational notification. Nil if it could not be
    /// saved.
    nonisolated private static func settleLeftNow(job: OutboxJob, reached: OutboxJob?, device: String,
                                                  outbox: Outbox, notice: FileNotice?, toApp: Bool) -> Ending? {
        // `toApp`: "Send from Warp Transfer" is opening the app, which shows the share: no notification.
        if SheetSettings.finishesInApp() || toApp {
            Diagnostics.log.notice("files: left the sheet, saved for the app (the setting is on)")
            do {
                try outbox.writeJob(reached ?? job, in: .staging)
                try outbox.commit(job.id)
            } catch {
                Diagnostics.log.error("left: \(String(describing: error), privacy: .public)")
                return nil
            }
            OutboxSignal.post()
            if toApp { return reached == nil ? .queued(device: device) : .notCompleted(device: device) }
            let posted = notice?.postNow(reached == nil ? .ready : .notCompleted) ?? false
            if reached != nil { return .notCompleted(device: device) }
            return posted ? .notified(device: device) : .queued(device: device)
        }
        Diagnostics.log.notice("files: left the sheet before it was sent: dropped")
        _ = try? outbox.remove(job.id, from: .staging)
        let (title, body) = FileSendEnding.droppedText(device: device)
        _ = ShareNotice.postNow(job: job.id, title: title, body: body, actionable: false)
        return .dropped(device: device)
    }

    /// After an attempt found the device unreachable: "<hostname>.local" through getaddrinfo, off
    /// the main thread and at most 2 s, while the sheet waits to try again. A laptop back on a new
    /// DHCP address is found this way; the sheet has no NSBonjourServices and never browses. The
    /// identity and host name check on connect guards against another device on that address.
    private func lookUpAddress(of peer: PeerEntry, stored: String) {
        let hostname = peer.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard lookupTask == nil, !hostname.isEmpty else { return }
        let id = peer.id
        lookupTask = Task {
            let found = await HostLookup.resolve(hostname)
            lookupTask = nil
            let shown = found ?? "nothing"
            Diagnostics.log.notice("lookup \(hostname, privacy: .public).local: \(shown, privacy: .public) (stored \(stored, privacy: .public))")
            // A loopback or link-local answer is never the device (the Simulator resolves its own
            // Mac's name to 127.0.0.1).
            if let found, found != stored, !Self.isLocalOnly(found) {
                resolvedAddress = (peer: id, address: found)
            } else {
                resolvedAddress = nil
            }
        }
    }

    /// `route` with the looked-up address, if it differs for this device. Used for one attempt
    /// only: the next one goes back to the stored address (and a failure looks the name up
    /// again), so a wrong answer never hides the address the app knows.
    private func withResolved(_ route: DirectRoute, peer: String) -> DirectRoute {
        guard let resolved = resolvedAddress, resolved.peer == peer, resolved.address != route.address else {
            return route
        }
        resolvedAddress = nil
        Diagnostics.log.notice("trying the looked-up address \(resolved.address, privacy: .public)")
        var route = route
        route.address = resolved.address
        return route
    }

    /// Loopback, unspecified or link-local: an address no other device answers on.
    static func isLocalOnly(_ address: String) -> Bool {
        let a = address.lowercased()
        return a.hasPrefix("127.") || a == "0.0.0.0" || a.hasPrefix("169.254.")
            || a == "::1" || a == "::" || a.hasPrefix("fe80:")
    }

    /// `ShareRouting.routeFiles` for this share, with the lease read now.
    private func fileRoute(root: URL, identity: AppIdentity?, presence: Presence?) -> FileShareRoute {
        ShareRouting.routeFiles(files: files, totalBytes: totalBytes, peer: chosenPeer, identity: identity,
                                presence: presence, lease: SheetLeaseFile(root: root).read(),
                                currentBoot: currentBootID(), now: .now)
    }

    /// The app, in its grace period, is all that keeps this share from going from the sheet
    /// (`ShareRouting.asksAppToLeave`): asks it to leave the network now (sheet.wants-network)
    /// and waits up to `DirectFileLimits.appLeave` for app.left-network, which it posts once its
    /// session has stopped and its ports are free. presence.json alone does not end the wait: the
    /// app writes "suspended" there before its session has stopped. A busy app says nothing, and
    /// the wait runs out. The host resigning active or leaving ends it at once. "Sending to
    /// <device>…" meanwhile; Cancel drops the share (the app, if it left, comes back on its next
    /// foreground). An expiring activity holds the time throughout (`askActivity`). False if the
    /// share was dropped or failed meanwhile; the caller then stops.
    private func askAppToLeave(device: String) async -> Bool {
        let observer: OutboxSignalObserver
        do {
            observer = try OutboxSignalObserver(name: OutboxSignal.appLeftNetwork, queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.appLeftNetwork = true }
            }
        } catch {
            // The answer could not be heard: decided again at once, as without asking.
            Diagnostics.log.error("route files: \(error.description, privacy: .public)")
            return true
        }
        defer { observer.cancel() }
        appLeftNetwork = false
        cancelledWhileAsking = false
        askingApp = true
        defer { askingApp = false }
        // Asked again while the sheet waits for a busy app: the waiting screen stays.
        let waiting = if case .retrying = phase { phase } else { Phase.connecting(device: device) }
        if phase != waiting { setPhase(waiting) }
        let job = jobID
        let owner = stagingOwner
        let outbox = self.outbox
        askActivity.begin(reason: "Sending a share") { [self] in
            // Out of time with the share still staged: as staging's own expiry. Once committed,
            // or claimed by a send, there is nothing to mark.
            guard owner.claim(), let outbox, (try? outbox.markInterrupted(job)) == true else { return }
            Task { @MainActor in stagingInterrupted() }
        }
        Diagnostics.log.notice("route files: asking the app to leave the network")
        let start = ContinuousClock.now
        if !OutboxSignal.post(name: OutboxSignal.sheetWantsNetwork) {
            Diagnostics.log.error("route files: could not post sheet.wants-network")
        }
        let deadline = start + DirectFileLimits.appLeave
        while !appLeftNetwork, !cancelledWhileAsking, !dismissedWhileSending, !closed, phase == waiting,
              host.mayStartFileSend, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = (ContinuousClock.now - start).components
        let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        if cancelledWhileAsking {
            Diagnostics.log.notice("route files: cancelled while asking the app, after \(milliseconds) ms")
            guard attempts.finish() else { return false }
            if let outbox { _ = try? outbox.remove(jobID, from: .staging) }
            closeDiscarded()
            return false
        }
        // Failed meanwhile (staging ran out of time), or closed.
        guard !closed, phase == waiting else { return false }
        if !host.mayStartFileSend {
            Diagnostics.log.notice("route files: the host is not active after \(milliseconds) ms: to the app")
        } else if appLeftNetwork {
            Diagnostics.log.notice("route files: app left the network after \(milliseconds) ms")
        } else {
            let presence = root.flatMap { PresenceFile(root: $0).read() }?.phase.rawValue ?? "none"
            Diagnostics.log.notice("""
                route files: app did not leave: no answer in \(milliseconds) ms (presence \(presence, privacy: .public)\
                \(self.dismissedWhileSending ? ", sheet swiped away" : "", privacy: .public))
                """)
        }
        return true
    }

    /// Sends the text from here. Success removes the staged job. A failure that proves nothing
    /// arrived is tried again from the sheet about every `DirectFileLimits.retryEvery` while it is
    /// on screen ("Looking for <device>…"; Cancel drops it); leaving the sheet then follows rule A
    /// (`textLeft`). Anything that may have arrived is committed as failed, which the app sends
    /// again only on a tap: never two copies.
    ///
    /// `route` nil: the app has not seen the device in a way the sheet can use yet
    /// (`QueueReason.noRoute`); it is looked for the same way, peers.json read on each pass.
    private func sendDirect(_ route: DirectRoute?, as identity: AppIdentity, to peer: PeerEntry) async {
        guard let outbox, let root else { return }
        var route = route
        // From here the send settles the staged job; the staging activity must not mark it.
        guard stagingOwner.claim() else { return fail(Self.interruptedMessage) }
        let target = OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)
        let device = deviceName(target) ?? peer.title
        let message = text
        let job = jobID
        let gates = GateBox()
        let settlement = SendSettlement()
        let toApp = self.toApp
        setPhase(.sending(device: device))
        onBusy?(true)
        sendActivity.begin(reason: "Sending a share") { [self] in
            // Out of time mid-send (the host left, the phone locked). Synchronous: the process may
            // be suspended as soon as this returns. The gate first, so that a dial or a call that
            // has not started never starts; the share is then kept for what the send got to.
            guard settlement.claim() else { return }
            let ending = Self.settleExpired(gates.close(), job: job, message: message, target: target,
                                            device: device, outbox: outbox, root: root, toApp: toApp.isSet)
            Task { @MainActor in sendExpired(ending) }
        }
        // The send's activity holds the time now; the staging one has nothing left to guard.
        activity.end()

        while true {
            let gate = SendGate()
            guard gates.open(gate) else { return }   // the expiry settled it
            var outcome: SendGate.Outcome
            if let route {
                outcome = await DirectSend.run(text: message, identity: identity, route: route, gate: gate)
                if case .queue(DirectSend.unknownSender, false) = outcome, !closed {
                    // The device restarted since it last saw this one: introduced first by a
                    // session of the sheet's own, as files go.
                    outcome = await sendTextFromSession(message, route: route, identity: identity, peer: peer,
                                                        gates: gates)
                }
            } else {
                outcome = .queue(reason: "no route", mayHaveArrived: false)
            }
            if case .queue(_, false) = outcome, !closed {
                // Nothing arrived: try again from the sheet while it is on screen.
                if let route { lookUpAddress(of: peer, stored: chosenPeer?.address ?? route.address) }
                setPhase(.retrying(device: device, message: "Looking for \(device)…"))
                let deadline = ContinuousClock.now + DirectFileLimits.retryEvery
                while ContinuousClock.now < deadline, !retryCancelled, !host.inBackground, !dismissedWhileSending,
                      !closed, !gates.isClosed, !appRequested {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if gates.isClosed || closed { return }
                if retryCancelled {
                    guard settlement.claim() else { return }
                    gates.close()
                    _ = try? outbox.remove(job, from: .staging)
                    return closeDiscarded()
                }
                if appRequested {
                    // "Send from Warp Transfer": the app has opened.
                    guard settlement.claim() else { return }
                    gates.close()
                    return await commit()
                }
                if host.inBackground || dismissedWhileSending {
                    guard settlement.claim() else { return }
                    gates.close()
                    return await textLeft(device: device)
                }
                // The device's address as the app knows it now (`refreshPeers`).
                refreshPeers()
                if let fresh = chosenPeer, fresh.id == peer.id,
                   case .direct(let next) = ShareRouting.route(textOnly: true, text: message, peer: fresh,
                                                               identity: identity) {
                    route = next
                }
                if let current = route { route = withResolved(current, peer: peer.id) }
                setPhase(.sending(device: device))
                continue
            }
            if case .queue(_, true) = outcome, !closed, !gates.isClosed {
                // May have arrived: never sent again by itself, and not handed to the app (owner,
                // 2026-12-10). "Send Again" sends it once more, only on that tap; Done drops it.
                tryAgainTapped = false
                setPhase(.notSent(device: device, message: "May not have reached \(device)."))
                onBusy?(false)
                while !tryAgainTapped, !closed, !gates.isClosed, !host.inBackground, !appRequested {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if gates.isClosed || closed { return }   // the expiry settled it, or Done dropped it
                if host.inBackground || appRequested {
                    guard settlement.claim() else { return }
                    gates.close()
                    return await textLeft(device: device, mayHaveArrived: true)
                }
                Diagnostics.log.notice("text: Send Again")
                setPhase(.sending(device: device))
                onBusy?(true)
                continue
            }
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
            return
        }
    }

    /// A text the device refused from a sender it does not know (it restarted since it last saw
    /// this phone; `DirectNote` only dials): sent from a session of the sheet's own on the app's
    /// ports, as files go (`FileSend` with a text payload): lease, bind, register, online, then
    /// the call; net.wanted and the lease as for files. Its outcome as `DirectSend`'s: a session
    /// that could not reach the device is nothing sent, a call that started and failed may have
    /// arrived. The expiry handler cuts it through `gates`. The staged job stays the caller's.
    private func sendTextFromSession(_ message: String, route: DirectRoute, identity: AppIdentity,
                                     peer: PeerEntry, gates: GateBox) async -> SendGate.Outcome {
        guard let root else { return .queue(reason: "no App Group", mayHaveArrived: false) }
        Diagnostics.log.notice("text: the device does not know this one: sending from a session")
        let target = OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)
        let job = OutboxJob(id: jobID, target: target, payload: .text(message), compress: false)
        let send: FileSend
        do {
            send = try FileSend(request: FileSend.Request(root: root, job: job, identity: identity, route: route,
                                                          groupCode: Self.readGroupCode))
        } catch {
            Diagnostics.log.error("text session: \(String(describing: error), privacy: .public)")
            return .queue(reason: String(describing: error), mayHaveArrived: false)
        }
        // Closed: the expiry handler has settled the share.
        guard gates.open(send.textCall, session: send) else {
            return .queue(reason: "settled", mayHaveArrived: false)
        }
        let result = await send.run()
        let outcome = await send.textCall.outcome()
        Diagnostics.log.notice("text session: \(result.reason.description, privacy: .public)")
        return outcome
    }

    /// Rule A for a text the sheet was trying again: saved for the app with "Finish in Warp
    /// Transfer" on (as before), otherwise dropped with a notification that says so.
    /// `mayHaveArrived`: saved as failed, which the app sends again only on a tap.
    private func textLeft(device: String, mayHaveArrived: Bool = false) async {
        if SheetSettings.finishesInApp() || toApp.isSet || appRequested {
            return mayHaveArrived ? await commit(state: .failed, lastError: Self.unconfirmedError) : await commit()
        }
        Diagnostics.log.notice("text: left the sheet before it was sent: dropped")
        if let outbox { _ = try? outbox.remove(jobID, from: .staging) }
        committed = true
        heartbeatTask?.cancel()
        let (title, body) = mayHaveArrived
            ? ("May not have reached \(device)", "The share sheet closed before it was confirmed.")
            : FileSendEnding.droppedText(device: device)
        _ = await ShareNotice.post(job: jobID, title: title, body: body, actionable: false)
        end(.dropped(device: device))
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
                                                  outbox: Outbox, root: URL, toApp: Bool) -> Ending? {
        let mayHaveArrived: Bool
        switch outcome {
        case .sent:
            recordSent(job: job, message: message, peer: target.peer, outbox: outbox, root: root)
            return .sent(device: device)
        case .queue(let reason, let arrived):
            Diagnostics.log.notice("expired send: \(reason, privacy: .public); may have arrived: \(arrived, privacy: .public)")
            mayHaveArrived = arrived
        }
        if !SheetSettings.finishesInApp(), !toApp {
            // Rule A: the user left: dropped, and a notification says so. Also a text that may have
            // arrived: never the app's unless the setting is on (owner, 2026-12-10).
            _ = try? outbox.remove(job, from: .staging)
            let (title, body) = mayHaveArrived
                ? ("May not have reached \(device)", "The share sheet closed before it was confirmed.")
                : FileSendEnding.droppedText(device: device)
            _ = ShareNotice.postNow(job: job, title: title, body: body, actionable: false)
            return .dropped(device: device)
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

    // MARK: Files from the sheet

    /// One attempt to send the files from here, with a session of the sheet's own on the app's
    /// ports (vault 18.10, step 2; `FileSend`). The sheet keeps whatever it does not deliver while
    /// it is on screen (`FileSend.Request.keepsShare`, `FileSendEnding.next`): a share never pulled
    /// is offered again by itself after a wait, one whose pull reached the device only on Try
    /// Again. Only once the user left, with "Finish in Warp Transfer" on, does the share go to the
    /// app in a shape it already handles, as before. True if the caller should try again.
    private func sendFiles(_ route: FileRoute, as identity: AppIdentity, to peer: PeerEntry) async -> Bool {
        guard let root else { return false }
        // Checked here, with no suspension point between this and the send being set and shown
        // below: every host event from then on finds the send and acts on it (`hostEvent`).
        guard host.mayStartFileSend else {
            // Send was tapped while staging ran, and the host resigned active or left before it
            // ended. Left: rule A. Only resigned (Control Center, a call): wait for it to return.
            Diagnostics.log.notice("route files: the host is not active")
            if host.inBackground || dismissedWhileSending {
                guard beginKeeping(), attempts.finish() else { return false }
                await leaveKept()
                return false
            }
            return await waitInSheet(message: "Sending to \(chosenDevice)…", every: DirectFileLimits.waitForAppEvery)
        }
        guard beginKeeping() else { return false }
        // The app opened meanwhile ("Send from Warp Transfer"): the loop hands it the share.
        if appRequested { return true }
        let target = OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)
        let device = deviceName(target) ?? peer.title
        let job = OutboxJob(id: jobID, target: target, payload: .files(files), compress: !Self.isMediaOnly(files))
        let leaving = self.leaving
        let toApp = self.toApp
        let appChosen = self.appChosen
        let send: FileSend
        do {
            send = try FileSend(request: FileSend.Request(
                root: root, job: job, identity: identity, route: route, groupCode: Self.readGroupCode,
                keepsShare: { reason in
                    // "Send from Warp Transfer" opened the app: the app's. Otherwise kept for the
                    // sheet unless the user left and wants the app to finish it (the setting, or
                    // the app being opened by the button).
                    if appChosen.isSet { return false }
                    return !((leaving.isSet || FileSendEnding.isLeave(reason))
                             && (SheetSettings.finishesInApp() || toApp.isSet))
                }))
        } catch {
            Diagnostics.log.error("files: \(String(describing: error), privacy: .public)")
            guard attempts.finish() else { return false }
            await commit()
            return false
        }
        guard attempts.begin(send) else { return false }
        fileSend = send
        setPhase(.connecting(device: device))
        // Not swiped away from here on: the sheet keeps the share until it is sent.
        onBusy?(true)

        let result = await send.run { [weak self] update in
            Task { @MainActor in self?.apply(update, device: device) }
        }
        let networkCut = FileSendEnding.isNetworkCut(
            result, networkWasDown: localNetwork.wasDown(within: FileSendEnding.networkCutWindow))
        let next = FileSendEnding.next(for: result, left: leaving.isSet, networkCut: networkCut,
                                       resends: autoResends)
        let ends = switch next {
        case .retry, .tryAgain, .resend: false
        case .ended, .left, .toApp: true
        }
        guard attempts.endAttempt(finishing: ends) else { return false }   // settled elsewhere
        fileSend = nil
        stoppingFiles = false
        Diagnostics.log.notice("""
            files: \(String(describing: result.outcome), privacy: .public), \
            \(String(describing: result.placement), privacy: .public), \(result.reason.description, privacy: .public) \
            → \(String(describing: next), privacy: .public)
            """)
        if case .reached = result.outcome, result.placement == .restaged { reachedJob = result.job }
        switch next {
        case .ended:
            await filesEnded(result, device: device)
            return false
        case .left:
            await leaveKept()
            return false
        case .toApp:
            // No group code or ports, or the app in front asked for its ports (an iPad): it sends it.
            await commit()
            return false
        case .retry(.app):
            return await waitInSheet(message: "Waiting for \(Self.appName) to finish…",
                                     every: DirectFileLimits.waitForAppEvery)
        case .retry(.device):
            if retryCancelled {
                guard attempts.finish() else { return false }
                dropCancelled()
                return false
            }
            switch result.reason {
            case .unreachable, .notOnline: lookUpAddress(of: peer, stored: chosenPeer?.address ?? route.address)
            default: break
            }
            return await waitInSheet(message: Self.lookingMessage(for: result.reason, device: device),
                                     every: DirectFileLimits.retryEvery)
        case .resend:
            // Cut by the network (owner, 2026-12-11): offered again by itself once the local
            // network is up (the loop waits for it), under a new key, with only what is missing.
            autoResends += 1
            Diagnostics.log.notice("files: cut by the network; automatic resend \(self.autoResends)")
            return keepUnfinished(after: result, peer: peer, device: device)
        case .tryAgain:
            let message: String = switch result.outcome {
            case .reached(true, false): "Not confirmed by \(device). It may have arrived."
            default: "Not sent completely to \(device)."
            }
            guard await offerTryAgain(message: message) else { return false }
            return keepUnfinished(after: result, peer: peer, device: device)
        }
    }

    /// "Waiting for Wi-Fi…" when this device has no network to the device; otherwise "Looking
    /// for <device>…".
    nonisolated static func lookingMessage(for reason: FileSend.Reason, device: String) -> String {
        let text = reason.description.lowercased()
        if text.contains("network is unreachable") || text.contains("network is down") {
            return "Waiting for Wi-Fi…"
        }
        return "Looking for \(device)…"
    }

    /// The send's expiry handler, synchronously (flow step 11): the gate settles for the stage
    /// reached, so no pull starts after it; the share is settled where it is; the session is cut
    /// at the socket and the ports are free; the lease is released. Also safe once the send has
    /// ended: it returns how it ended.
    nonisolated private static func settleExpiredFiles(_ send: FileSend) -> FileSend.Result {
        let result = send.expire()
        Diagnostics.log.notice("expired files: \(String(describing: result.outcome), privacy: .public), \(String(describing: result.placement), privacy: .public)")
        return result
    }

    /// The share's notification, synchronously, unless it has been posted: for the expiry handler
    /// and a hand-off that cannot wait, after which the process may be suspended (and killed)
    /// before the last screen's own `notice` runs. Returns whether one is up; nil if the result
    /// gets none.
    @discardableResult
    nonisolated private static func postNoticeNow(for result: FileSend.Result, _ notice: FileNotice) -> Bool? {
        guard let kind = FileSendEnding.notice(for: result) else { return nil }
        return notice.postNow(kind)
    }

    /// The group code for `FileSend`, read off the main thread (it may block on the Keychain).
    nonisolated private static func readGroupCode() -> String? {
        let code = AppGroupCode.read()
        Diagnostics.log.notice("files: \(code.description, privacy: .public)")
        if case .code(let value) = code { return value }
        return nil
    }

    /// The sheet's screen for where the send has got to. Updates come from any thread and may
    /// arrive late: a pull never goes back to waiting, and nothing changes once the share is
    /// settled.
    private func apply(_ update: FileSend.Update, device: String) {
        let pulling = if case .pulling = phase { true } else { false }
        switch phase {
        case .connecting, .awaitingAccept, .pulling: break
        default: return
        }
        switch update {
        case .connecting:
            guard !pulling else { return }
            setPhase(.connecting(device: device))
        case .awaitingAccept:
            guard !pulling else { return }
            setPhase(.awaitingAccept(device: device, since: .now))
        case .pulling(let bytes, let total, let rate):
            showPull(device: device, bytes: bytes, total: total, rate: rate, finishing: false, first: !pulling)
        case .finishing:
            var bytes: UInt64 = 0, total: UInt64 = 0
            if case .pulling(_, let b, let t, _, _) = phase { bytes = b; total = t }
            showPull(device: device, bytes: max(bytes, total), total: total, rate: 0, finishing: true, first: !pulling)
        case .settling:
            setPhase(.settling(device: device))
        }
    }

    private func showPull(device: String, bytes: UInt64, total: UInt64, rate: Double, finishing: Bool, first: Bool) {
        let next = Phase.pulling(device: device, bytes: bytes, total: total, bytesPerSecond: rate, finishing: finishing)
        if first {
            setPhase(next)
            // Not swiped away mid-pull, if the system honours it (F16); else it finishes, then closes.
            onBusy?(true)
        } else {
            phase = next   // progress: not logged as a phase
        }
    }

    /// How a send of files from the sheet ended, on the sheet's last screen (flow step 9). What it
    /// says, and which notification it leaves, is `FileSendEnding`'s: the same as job.json.
    private func filesEnded(_ result: FileSend.Result, device: String) async {
        fileSend = nil
        stoppingFiles = false
        guard !closed, let outbox else { return }
        Diagnostics.log.notice("""
            files: \(String(describing: result.outcome), privacy: .public), \
            \(String(describing: result.placement), privacy: .public), \(result.reason.description, privacy: .public)
            """)
        if toApp.isSet, result.isForTheApp {
            // "Send from Warp Transfer": the app has it and shows it; no notification.
            settled(device: device)
            return done()
        }
        switch FileSendEnding.screen(for: result, notified: false) {
        case .interrupted:
            return fail(Self.interruptedMessage)
        case .failed:
            return fail("Couldn't hand this to \(Self.appName).")
        case .asCommitted:
            // Nothing went to the device: as if committed at Send.
            settled(device: device)
            return await handOff(result.job, outbox: outbox, committedAt: .now)
        default:
            settled(device: device)
        }
        var notified = false
        if let kind = FileSendEnding.notice(for: result) {
            switch await notice(result.job, outbox: outbox, kind: kind) {
            case .claimed: return end(.claimed)
            case .posted: notified = true
            case .notPosted: break
            }
        }
        switch FileSendEnding.screen(for: result, notified: notified) {
        case .sent: end(.sent(device: device))
        case .declined: end(.declined(device: device))
        case .closed: closeDiscarded()
        case .queued: end(.queued(device: device))
        case .notAccepted: end(.notAccepted(device: device))
        case .continuedInApp: end(.continuedInApp(device: device))
        case .notCompleted: end(.notCompleted(device: device))
        case .unconfirmed: end(.unconfirmed(device: device))
        case .stopped: end(.stopped(device: device))
        case .asCommitted, .interrupted, .failed: end(.queued(device: device))   // handled above
        }
    }

    /// The share is settled: it is the app's now, or gone. Nothing on screen may act on it while
    /// the last screen is decided.
    private func settled(device: String) {
        committed = true
        heartbeatTask?.cancel()
        if isSendingFiles { setPhase(.settling(device: device)) }
    }

    /// Cancel while the device asked: the job is gone; the sheet closes as on Cancel.
    private func closeDiscarded() {
        guard !closed else { return }
        closed = true
        stopTasks()
        // Logged (and, in Debug, saved) while the activities still hold the time.
        Diagnostics.phase("cancelled")
        activity.end()
        sendActivity.end()
        askActivity.end()
        onBusy?(false)
        onCancel?(CocoaError(.userCancelled))
    }

    /// Cancel while connecting or waiting for Accept: the share is dropped (once pulling, as Stop).
    /// Also while the sheet waits for the app to leave the network (`askAppToLeave`), or waits to
    /// try again (`retrying`).
    func cancelSending() {
        if askingApp { cancelledWhileAsking = true }
        if case .pulling = phase {} else { retryCancelled = true }
        fileSend?.cancel()
    }

    /// Stop during the pull: cut, and saved for a tap.
    func stopSending() {
        guard let fileSend, !stoppingFiles else { return }
        stoppingFiles = true
        fileSend.stop()
    }

    /// The host's lifecycle (`HostWatch`). While files are sent from here, leaving the host (Home,
    /// the lock, an app switch) hands the share to the app before the pull, and during it lets it
    /// finish only if little is left. Without an expiring activity, leaving or resigning active
    /// (Control Center, a call) settles the share at once and cuts the session, since the sheet
    /// may be suspended as soon as this returns; its notification goes at once too.
    func hostEvent(_ event: HostEvent) {
        Diagnostics.hostEvent(event.rawValue)
        let action = host.record(event.watched, activityHeld: sendActivity.isHeld)
        if event == .didBecomeActive { leaving.clear() }
        guard isSendingFiles else { return }
        switch action {
        case .none:
            if event == .willResignActive { Diagnostics.log.notice("resign active: the activity holds the time") }
        case .handOff(let why):
            leaving.set()
            // Between attempts the waiting loop sees the host in the background (rule A).
            fileSend?.handOff(why)
        case .handOffNow(let why):
            leaving.set()
            Diagnostics.log.notice("\(event.rawValue, privacy: .public) with no activity: settling at once")
            if let fileSend {
                let result = fileSend.handOffNow(why)
                if result.placement == .restaged {
                    // Dropped (or saved) now: the sheet may be suspended as soon as this returns.
                    guard attempts.finish() else { return }
                    let reached: OutboxJob? = if case .reached = result.outcome { result.job } else { reachedJob }
                    settleLeftAtOnce(reached: reached)
                } else if let fileNotice {
                    Self.postNoticeNow(for: result, fileNotice)
                }
            } else if keeping, attempts.finish() {
                settleLeftAtOnce(reached: reachedJob)
            }
        }
    }

    /// Rule A at once, from a host event with no activity held: the share kept in staging/.
    private func settleLeftAtOnce(reached: OutboxJob?) {
        guard let outbox, let peer = chosenPeer else { return }
        let target = OutboxJob.Target(peer: peer.id, title: peer.title, address: peer.address)
        let job = OutboxJob(id: jobID, target: target, payload: .files(files), compress: !Self.isMediaOnly(files))
        sendExpired(Self.settleLeftNow(job: job, reached: reached, device: chosenDevice, outbox: outbox,
                                       notice: fileNotice, toApp: toApp.isSet))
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
            let mediaOnly = if case .files(let list) = payload { Self.isMediaOnly(list) } else { false }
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
        if appRequested || toApp.isSet {
            // "Send from Warp Transfer": the app has it and shows it; no notification.
            return done()
        }
        if state == .failed, let device = deviceName(job.target) {
            // The app does not send a failed text by itself, so there is nothing to wait for.
            guard await notice(job, outbox: outbox) != .claimed else { return end(.claimed) }
            return end(.unconfirmed(device: device))
        }
        await handOff(job, outbox: outbox, committedAt: committedAt)
    }

    /// HEIC, HEVC and JPEG do not compress; zlib would only cost the phone CPU.
    static func isMediaOnly(_ files: [OutboxJob.File]) -> Bool {
        files.allSatisfy { ItemKind(uti: $0.uti).isMedia }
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
        guard await notice(job, outbox: outbox) != .claimed else { return end(.claimed) }
        end(.queued(device: deviceName(job.target)))
    }

    enum NoticeResult { case posted, notPosted, claimed }

    /// Posts the job's notification unless the app has, or (files from the sheet) the expiry
    /// handler or a hand-off that could not wait has. `kind` is for files from the sheet; any
    /// other share gets "Ready to send". `.claimed` if the app took the job meanwhile.
    private func notice(_ job: OutboxJob, outbox: Outbox, kind: FileSendEnding.Notice = .ready) async -> NoticeResult {
        let posted: Bool
        if outbox.isNoticed(jobID) {
            posted = true
        } else if let fileNotice {
            posted = await fileNotice.post(kind)
        } else {
            posted = await ShareNotice.post(job: jobID, summary: noticeSummary(for: job), device: deviceName(job.target))
        }
        // The app may have sent the job, and withdrawn its notification, while this one was
        // on its way. The app removes the job before it withdraws, so whichever comes last
        // removes the notification.
        if !isPending(outbox) {
            ShareNotice.withdraw(job: jobID)
            return .claimed
        }
        return posted ? .posted : .notPosted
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
        askActivity.end()
        onBusy?(false)
        if dismissedWhileSending || appRequested { return done() }
        switch ending {
        case .claimed, .sent, .waitingInApp:
            // Long enough to read, then out of the way.
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                done()
            }
        case .notified, .queued, .unconfirmed, .declined, .notAccepted, .continuedInApp, .notCompleted, .stopped,
             .dropped:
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
    /// settles, and then the sheet closes. Files not yet pulled go to the app at once, as on
    /// "Continue in Warp Transfer"; a pull finishes first.
    func sheetDismissed() {
        guard !closed else { return }
        if case .notSent = phase { return done() }
        if isSending {
            dismissedWhileSending = true
            if let fileSend, !isPullingFiles { fileSend.handOff(.dismissed) }
            return
        }
        if committed { done() } else { cancel() }
    }

    /// Done on an end screen. On "Not sent completely" it drops the share the sheet kept.
    func done() {
        guard !closed else { return }
        if case .notSent = phase, !committed {
            guard attempts.finish() else { return }
            Diagnostics.log.notice("files: not sent; dropped on Done")
            if let outbox { _ = try? outbox.remove(jobID, from: .staging) }
            committed = true
        }
        closed = true
        stopTasks()
        // Logged (and, in Debug, saved) while the activities still hold the time.
        Diagnostics.phase("closed")
        activity.end()
        sendActivity.end()
        askActivity.end()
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
        Diagnostics.log.notice("failed: \(message, privacy: .public)")
        // Set (and its log saved, in Debug) while the activities still hold the time.
        setPhase(.failed(message))
        activity.end()
        sendActivity.end()
        askActivity.end()
        onBusy?(false)
        if dismissedWhileSending { done() }
    }

    private func stopTasks() {
        heartbeatTask?.cancel()
        stopProgressUpdates()
        localNetwork.cancel()
    }

    private var isSending: Bool {
        if case .sending = phase { return true }
        return isSendingFiles
    }

    /// Files are being sent from the sheet, or the send is being settled.
    private var isSendingFiles: Bool {
        switch phase {
        case .connecting, .awaitingAccept, .pulling, .settling, .retrying, .notSent: true
        default: false
        }
    }

    /// The sheet has finished: `completeRequest` or `cancelRequest` has been called, or is.
    var isClosed: Bool { closed }

    private var isPullingFiles: Bool {
        if case .pulling = phase { true } else { false }
    }

    /// Cancel in the toolbar while files are being offered: it drops the share.
    var canCancelSending: Bool {
        switch phase {
        case .connecting, .awaitingAccept, .retrying: !closed
        default: false
        }
    }

    // MARK: Choose in Warp Transfer opens the app

    /// "Choose in Warp Transfer" opens the app with the share, which the app lists for a device to
    /// be chosen (`OutboxCoordinator.open`), instead of the sheet saving it for later (owner,
    /// 2026-12-17). Off unless the extension is built with WT_CHOOSE_OPENS_APP=YES
    /// (Config/Share.xcconfig).
    static let chooseOpensApp: Bool = {
        #if CHOOSE_OPENS_APP
        #if !DEBUG
        #warning("CHOOSE_OPENS_APP is on in a Release build: \"Choose in Warp Transfer\" opens the app. See Config/Share.xcconfig.")
        #endif
        return true
        #else
        return false
        #endif
    }()

    /// The "Choose in Warp Transfer" row. With `chooseOpensApp` it also sends, as Send would: once
    /// the share is staged, `deliver` opens the app.
    func chooseApp() {
        destination = .app
        if Self.chooseOpensApp { send() }
    }

    /// From `deliver`, the share staged and the sheet committing: opens the app with
    /// warptransfer://share?job=<id>. True once it opened; the share is then the app's, as after
    /// "Send from Warp Transfer". False if it could not: the caller saves the share for the app.
    private func openAppToChoose() async -> Bool {
        // Not while "Send from Warp Transfer" is opening it: that open settles the share (toApp).
        guard canOpenApp, let openApp, !openingApp, !appOpenFailed, !appRequested, !closed, !committed,
              let url = URL(string: "warptransfer://share?job=\(jobID.uuidString)") else { return false }
        // Leaving meanwhile (opening the app sends the host to the background) gives it the share.
        toApp.set()
        // The completion and the commit after it must still run with the host in the background.
        openActivity.begin(reason: "Opening \(Self.appName)") {}
        Diagnostics.log.notice("open app (Choose in \(Self.appName, privacy: .public)): \(url.absoluteString, privacy: .public)")
        let success = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            openApp(url) { continuation.resume(returning: $0) }
        }
        Diagnostics.log.notice("open app: success \(success, privacy: .public)")
        if success {
            appChosen.set()
            appRequested = true
        } else {
            toApp.clear()
            appOpenFailed = true
            openActivity.end()
        }
        return success
    }

    // MARK: Send from Warp Transfer

    /// "Send from Warp Transfer" is offered, never chosen automatically: (a) for a share whose
    /// estimate is over `DirectFileLimits.maxEstimate`, on the confirm screen and until the pull
    /// starts, and (b) once "Looking for <device>…" has shown for `lookingOffer`. Only if the
    /// host's UIApplication was found, and not again once opening it failed.
    var offersApp: Bool {
        guard canOpenApp, openApp != nil, !appOpenFailed, !openingApp, !appRequested, !closed, !committed,
              chosenPeer != nil else { return false }
        switch phase {
        case .choosing: return isOverDirectLimit
        case .connecting, .awaitingAccept, .retrying, .sending: return isOverDirectLimit || lookedLong
        default: return false
        }
    }

    /// The button: opens the app with warptransfer://share?job=<id> first. Only once that
    /// succeeded does the share go to the app (`appOpened`); until then the sheet keeps sending.
    func sendFromApp() {
        guard offersApp, let openApp,
              let url = URL(string: "warptransfer://share?job=\(jobID.uuidString)") else { return }
        openingApp = true
        toApp.set()
        // Opening the app sends the host to the background: the completion must still run.
        if !sendActivity.isHeld { openActivity.begin(reason: "Opening \(Self.appName)") {} }
        Diagnostics.log.notice("open app: \(url.absoluteString, privacy: .public)")
        openApp(url) { [weak self] success in
            Task { @MainActor in self?.appOpened(success) }
        }
    }

    /// The app opened, or not. Opened: the share goes to it exactly once, through the hand-off the
    /// sheet is at (a running send's, the waiting loops', or a commit from the confirm screen),
    /// and the sheet closes. If the app asked for its ports first (net.wanted), that path has
    /// given it the share already. Not opened: nothing is handed off; the button goes away.
    private func appOpened(_ success: Bool) {
        openingApp = false
        Diagnostics.log.notice("open app: success \(success, privacy: .public)")
        guard success else {
            toApp.clear()
            appOpenFailed = true
            openActivity.end()
            return
        }
        appChosen.set()
        appRequested = true
        guard !closed else { return openActivity.end() }
        // Already the app's (net.wanted, the host left meanwhile) or sent: just close.
        if committed { return done() }
        switch phase {
        case .choosing:
            setPhase(.committing)
            Task {
                if stagingDone { await deliver() }
                openActivity.end()
            }
            return
        case .connecting, .awaitingAccept, .pulling:
            // Before the pull, withdrawn and committed for the app (`keepsShare`); a pull already
            // under way finishes from here. Without a send running, the loops see `appRequested`.
            fileSend?.handOff(.continueInApp)
        default:
            break   // waiting between attempts, a text, "May not have reached": their loops see it
        }
        openActivity.end()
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

    /// The files' total size, once staged.
    private var totalBytes: UInt64 {
        files.reduce(UInt64(0)) { total, file in
            let (sum, overflow) = total.addingReportingOverflow(file.bytes)
            return overflow ? .max : sum
        }
    }

    /// What past transfers to `peer` on the network it is reached on now say (`LinkHistory`): bytes
    /// per second, or nil without any. The network is looked up each time (the sheet may wait out
    /// a Wi-Fi drop or move to another network); the history is read once per sheet. Matches how
    /// the share goes: photos and videos uncompressed, anything else through zlib.
    private func historyRate(for peer: PeerEntry) -> Double? {
        guard let root, let network = NetworkKey.towards(peer.address) else { return nil }
        let compressed = !Self.isMediaOnly(files)
        let key = "\(peer.id) \(network) \(compressed)"
        if let known = linkRates[key] { return known }
        let samples = linkSamples ?? LinkHistory(url: root.appending(path: LinkHistory.fileName)).samples()
        linkSamples = samples
        let rate = LinkHistory.bytesPerSecond(in: samples, peer: peer.id, network: network, direction: .send,
                                              compressed: compressed)
        linkRates[key] = .some(rate)
        return rate
    }

    /// "about 15 s", "about 4 min": how long the chosen device should take, from past transfers to
    /// it on this network (`LinkHistory`). Nil without them: nothing is measured before a share
    /// (owner, 2026-12-18), so the estimate shows only when there is history.
    var estimateText: String? {
        guard stagingDone, !files.isEmpty, let peer = chosenPeer, let rate = historyRate(for: peer), rate > 0
        else { return nil }
        return "about " + Self.duration(seconds: Double(totalBytes) / rate)
    }

    /// "15 s", "4 min", "1 h 20 min", rounded up.
    static func duration(seconds: Double) -> String {
        let whole = max(1, Int(min(seconds, 359_999).rounded(.up)))
        if whole < 60 { return "\(whole) s" }
        let minutes = (whole + 59) / 60
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    /// The estimate is over `DirectFileLimits.maxEstimate`: still sent from the sheet (no size
    /// limit since 2026-12-10), which says "Keep this open until it's sent."
    var isOverDirectLimit: Bool {
        guard stagingDone, !files.isEmpty else { return false }
        // Past transfers to the chosen device on this network, when there are any; else the rate
        // the sheet assumes.
        guard let peer = chosenPeer, let rate = historyRate(for: peer), rate > 0 else {
            return !DirectFileLimits.fits(bytes: totalBytes)
        }
        return Double(totalBytes) / rate > Double(DirectFileLimits.maxEstimate.components.seconds)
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

    /// "2 shares (1.1 GB) waiting in Warp Transfer"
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
        // How long "Looking for <device>…" has shown, across the attempts in between (`offersApp`).
        switch new {
        case .retrying(_, let message) where message.hasPrefix("Looking for"):
            if lookingSince == nil {
                let since = Date.now
                lookingSince = since
                Task { [weak self] in
                    try? await Task.sleep(for: Self.lookingOffer)
                    guard let self, self.lookingSince == since else { return }
                    self.lookedLong = true
                }
            }
        case .retrying, .connecting, .sending, .committing, .settling:
            // Each attempt ends settling: still looking.
            break
        default:
            lookingSince = nil
            lookedLong = false
        }
        let name = switch new {
        case .preparing: "preparing"
        case .choosing: "choosing"
        case .committing: "committing"
        case .sending: "sending"
        case .connecting: "files: connecting"
        case .awaitingAccept: "files: waiting for Accept"
        case .pulling: "files: pulling"
        case .settling: "files: settling"
        case .retrying(_, let message): "retrying: \(message)"
        case .notSent: "files: not sent, Try Again or Done"
        case .handedOff(.claimed): "handed off: claimed"
        case .handedOff(.sent): "handed off: sent"
        case .handedOff(.waitingInApp): "handed off: waiting in the app"
        case .handedOff(.notified): "handed off: notified"
        case .handedOff(.queued): "handed off: queued"
        case .handedOff(.unconfirmed): "handed off: unconfirmed"
        case .handedOff(.declined): "handed off: declined"
        case .handedOff(.notAccepted): "handed off: not accepted"
        case .handedOff(.continuedInApp): "handed off: continued in the app"
        case .handedOff(.notCompleted): "handed off: not completed"
        case .handedOff(.stopped): "handed off: stopped"
        case .handedOff(.dropped): "dropped: the sheet was left"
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

/// Files: who settles a share the sheet keeps between attempts. One attempt's `FileSend` at a
/// time; the share is settled once, by the main loop (`finish`, `endAttempt(finishing: true)`),
/// the expiry handler (`expire`), or a host event that cannot wait (`finish`).
final class FileAttempts: Sendable {
    private struct State: Sendable {
        var over = false
        var send: FileSend?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isOver: Bool { state.withLock { $0.over } }

    /// A new attempt; false once the share is settled (nothing may be offered then).
    func begin(_ send: FileSend) -> Bool {
        state.withLock { state in
            guard !state.over else { return false }
            state.send = send
            return true
        }
    }

    /// The attempt has returned. `finishing`: its result ends the share. False if the share was
    /// settled elsewhere meanwhile.
    func endAttempt(finishing: Bool) -> Bool {
        state.withLock { state in
            guard !state.over else { return false }
            state.send = nil
            if finishing { state.over = true }
            return true
        }
    }

    /// Claims the settlement; false if it was claimed already.
    func finish() -> Bool {
        state.withLock { state in
            guard !state.over else { return false }
            state.over = true
            return true
        }
    }

    /// The expiry handler's claim, with the attempt running now, if any, for it to expire.
    func expire() -> (claimed: Bool, send: FileSend?) {
        state.withLock { state in
            guard !state.over else { return (false, nil) }
            state.over = true
            defer { state.send = nil }
            return (true, state.send)
        }
    }
}

/// The host went to the background (or the time ran out) since the send began; read at a
/// settlement on any thread.
final class LeaveFlag: Sendable {
    private let flag = OSAllocatedUnfairLock(initialState: false)
    var isSet: Bool { flag.withLock { $0 } }
    func set() { flag.withLock { $0 = true } }
    func clear() { flag.withLock { $0 = false } }
}

/// Text: the attempt's `SendGate`, so that the expiry handler expires the one running now, and no
/// attempt starts after it. An attempt through a session of the sheet's own (`FileSend`) is cut
/// with it.
final class GateBox: Sendable {
    private struct State: Sendable {
        var closed = false
        var gate: SendGate?
        var session: FileSend?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isClosed: Bool { state.withLock { $0.closed } }

    /// False once closed. `session`: the attempt's, whose call `gate` is.
    func open(_ gate: SendGate, session: FileSend? = nil) -> Bool {
        state.withLock { state in
            guard !state.closed else { return false }
            state.gate = gate
            state.session = session
            return true
        }
    }

    /// Closes the box and expires the attempt running now (a fresh gate's outcome if none ran).
    /// A session is cut synchronously, after its gate has decided: its ports are free and its
    /// lease released when this returns.
    @discardableResult
    func close() -> SendGate.Outcome {
        let (gate, session) = state.withLock { state -> (SendGate, FileSend?) in
            state.closed = true
            defer { state.session = nil }
            if let gate = state.gate { return (gate, state.session) }
            let fresh = SendGate()
            state.gate = fresh
            return (fresh, nil)
        }
        let outcome = gate.expire()
        session?.expire()
        return outcome
    }
}

/// "<hostname>.local" through getaddrinfo (mDNSResponder answers it; the sheet itself never
/// browses). IPv4 first, then a routable IPv6. Nil if nothing came back within `limit` seconds;
/// the blocking call is left to finish on its own.
enum HostLookup {
    static func resolve(_ hostname: String, limit: Double = 2) async -> String? {
        let host = hostname.hasSuffix(".local") ? hostname : hostname + ".local"
        let box = OSAllocatedUnfairLock<CheckedContinuation<String?, Never>?>(initialState: nil)
        @Sendable func finish(_ value: String?) {
            box.withLock { slot -> CheckedContinuation<String?, Never>? in
                defer { slot = nil }
                return slot
            }?.resume(returning: value)
        }
        return await withCheckedContinuation { continuation in
            box.withLock { $0 = continuation }
            DispatchQueue.global(qos: .userInitiated).async { finish(HostLookup.lookup(host)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) { finish(nil) }
        }
    }

    private static func lookup(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(first) }
        var ipv4: String?
        var ipv6: String?
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let text = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                if info.pointee.ai_family == AF_INET {
                    ipv4 = ipv4 ?? text
                } else if ipv6 == nil, !text.lowercased().hasPrefix("fe80") {
                    ipv6 = text
                }
            }
            cursor = info.pointee.ai_next
        }
        return ipv4 ?? ipv6
    }
}
