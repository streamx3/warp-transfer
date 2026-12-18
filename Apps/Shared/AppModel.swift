// SPDX-License-Identifier: MPL-2.0

import Foundation
import Observation
import WarpCore
#if os(iOS)
import OutboxKit
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// A message for the user, shown as an alert.
struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

/// Forget Device, waiting for the user to confirm (`AppModel.requestForget`).
struct ForgetRequest: Identifiable {
    let peer: ConnectID
    let title: String
    /// iOS: shares queued for the device when the confirmation was shown, which forgetting
    /// deletes. Always empty on macOS.
    let shares: [UUID]
    var id: ConnectID { peer }
}

/// A text note as the UI shows it. Mirrors `WarpCore.TextNote`, which has no public initialiser,
/// so that the app can show a note it sent even if the session does not echo it back.
struct NoteItem: Identifiable, Hashable {
    let id: UUID
    let peer: ConnectID
    let direction: TransferDirection
    let text: String
    let date: Date
    /// Added by the app after a successful `sendText`; replaced if the session echoes the note.
    var isLocalEcho = false

    init(_ note: TextNote) {
        id = note.id
        peer = note.peer
        direction = note.direction
        text = note.text
        date = note.date
    }

    init(sent text: String, to peer: ConnectID) {
        id = UUID()
        self.peer = peer
        direction = .outgoing
        self.text = text
        date = .now
        isLocalEcho = true
    }

    #if os(iOS)
    /// A message the share sheet sent by itself. Not a local echo: no session ever echoes it, and
    /// an echo of a later message with the same text must not replace it.
    init(id: UUID, sent text: String, to peer: ConnectID, date: Date) {
        self.id = id
        self.peer = peer
        direction = .outgoing
        self.text = text
        self.date = date
    }
    #endif
}

/// Where the group code stands. It lives in the Keychain, and reading it can wait on a system
/// dialog, so the app starts without it and the network service waits for it.
enum GroupCodeStatus: Equatable {
    case loading
    case ready
    /// The Keychain refused (access denied, keychain locked...). The service stays off rather
    /// than fall back to the default code.
    case unreadable(String)
}

/// A settings change as the user made it: the fields where `edited` differs from `base`.
struct SettingsPatch: Sendable {
    let id = UUID()
    let edited: AppSettings
    let base: AppSettings
}

#if os(iOS)
/// Why `AppModel.sendQueued` failed.
struct QueuedSendError: Error {
    let underlying: any Error
    /// The key of the record the failed call made, if it made one. The record is gone, but the
    /// offer may have reached the device under this key.
    let key: UInt64?
}

private extension TransferState {
    var isFailed: Bool {
        if case .failed = self { true } else { false }
    }
}
#endif

#if os(iOS)
/// What the lease gate left for the next foreground: the app left the front while it waited, and
/// nothing starts in the background because of a wait (`AppModel.yieldToSheet`).
private enum DeferredStart {
    /// `session.resume()`.
    case resume
    /// `session.start()`, after `resume()` (which does nothing unless the session is suspended).
    case start
}
#endif

/// Where the app stands between the foreground and iOS freezing it.
enum BackgroundPhase {
    case foreground
    /// In the background, still reachable for `AppModel.backgroundGrace`.
    case grace
    /// The session has been told to suspend (or has suspended).
    case suspended
}

/// Why the app suspects the local network is out of reach.
enum NetworkHint {
    /// Devices were discovered but none could be reached for a while.
    case peersUnreachable
    /// The service has been running for a while and nothing showed up.
    case nothingFound
}

/// The app's single source of truth.
///
/// Owns the `WarpSession`, runs the one task that consumes `session.events` (the stream is
/// single-consumer) and folds every event into the observable dictionaries below. Views read
/// those and call the intent methods; nothing else talks to the session.
@Observable
@MainActor
final class AppModel {
    // MARK: Observed state

    private(set) var status: ServiceStatus = .stopped
    private(set) var peers: [ConnectID: PeerSnapshot] = [:]
    private(set) var transfers: [TransferID: TransferSnapshot] = [:]
    private(set) var notes: [NoteItem] = []
    /// Incoming notes not yet seen, per peer.
    private(set) var unread: [ConnectID: Int] = [:]
    /// Incoming transfers that ended while their device's page was not on screen.
    private(set) var unseenReceived: [ConnectID: Set<TransferID>] = [:]
    /// Sends that ended undelivered (`endedUndelivered`) while their device's page was not on
    /// screen. Not counted in badges, but they keep a device that left the network listed
    /// (`visiblePeers`) until the user has seen how the send ended.
    private(set) var unseenUndelivered: [ConnectID: Set<TransferID>] = [:]
    /// Devices that had left the network when the session last started, with how many attempts
    /// on each have failed since. A start tries every known device again (`WarpSession.start`),
    /// and one still gone shows as connecting and unreachable for several seconds before it is
    /// offline again; the device list keeps hiding it meanwhile (`recheck`).
    private(set) var rechecking: [ConnectID: Int] = [:]
    /// The app is frontmost (scene active on iOS, app active on macOS).
    private(set) var isAppActive = true
    /// Bumped when a notification asks to show a device, so views can close what covers it.
    private(set) var revealRequest = 0
    private(set) var logLines: [String] = []
    private(set) var settings: AppSettings
    /// Devices whose offers are accepted without asking, on top of the global setting: "Accept
    /// automatically" on their page. Kept in app defaults by device id; Forget Device clears it.
    private(set) var autoAcceptDevices: Set<ConnectID>
    private(set) var groupCodeStatus: GroupCodeStatus = .loading
    /// `settings` with every change still waiting in the command chain applied: what they will be
    /// once those are saved. Settings forms show and edit this, so changes landing one by one in
    /// the background do not move fields under the user. Recomputed when a save fails.
    private(set) var pendingSettings: AppSettings
    /// Why the last group-code change was not saved. Shown next to the code in the settings form
    /// and, since the form may have been closed before the Keychain dialog was answered, in the
    /// status banner. Cleared by the next attempt to change the code, or by the user.
    private(set) var groupCodeSaveError: String?
    private(set) var downloadDirectory: URL
    private(set) var selectedPeer: ConnectID?
    var alert: AppAlert?
    /// The Connect to Address sheet is shown. Here rather than in a view, so that the menu
    /// command can open it with the window closed.
    var showsConnectSheet = false
    /// Forget Device is asking for confirmation.
    var forgetRequest: ForgetRequest?

    /// iOS: shown by the status banner in place of the service's state while a share sheet sends
    /// files on this app's ports (vault §18.10 step 2): "Finishing a share from the share sheet…
    /// 62%" while the app waits to start its session, then "Waiting for the share sheet to let go
    /// of the network…" while a failed start is tried again. Always nil on macOS.
    private(set) var sheetWait: String?

    /// When the service last entered `.running`.
    private(set) var runningSince: Date?
    /// When each peer started failing to connect (`.connecting` or `.unreachable`).
    private(set) var strugglingSince: [ConnectID: Date] = [:]

    // MARK: Plumbing

    let session: WarpSession
    /// The host name this device advertises (fixed for the process).
    let hostname: String

    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private let downloads: DownloadLocation
    @ObservationIgnored private var outgoing = OutgoingFiles()
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    /// Serialises start/stop/suspend/resume/update so they reach the session in order.
    @ObservationIgnored private var commandChain: Task<Void, Never>?
    /// Settings changes queued in `commandChain`, oldest first; see `pendingSettings`.
    @ObservationIgnored private var queuedPatches: [SettingsPatch] = []
    @ObservationIgnored private var isStarted = false
    /// Devices being forgotten, with the shares the user agreed to delete with them: cleared
    /// from the app once the session reports them removed (`purge`).
    @ObservationIgnored private var forgetting: [ConnectID: [UUID]] = [:]
    @ObservationIgnored private(set) var backgroundPhase = BackgroundPhase.foreground
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    #if os(iOS)
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    /// Sends what the share extension queued. Set by the app delegate before launch finishes,
    /// so before any view reads it.
    @ObservationIgnored private(set) var outbox: OutboxCoordinator?
    /// A share sheet sending files on this app's ports; nil without the App Group.
    @ObservationIgnored private let shareSheet: SheetLink?
    /// The lease gate's episode: its wait before a start, and its retries after a failed one.
    @ObservationIgnored private var startGate = AppStartGate()
    /// The next retry of a start that failed while a share sheet may have held the ports.
    @ObservationIgnored private var startRetry: Task<Void, Never>?
    @ObservationIgnored private var deferredStart: DeferredStart?
    /// The ports the session was last started with, or starts with next, for identity.json: a
    /// share sheet sending files binds the same two, and the second bind fails (vault §18.10 step
    /// 2). nil while a change of ports is applied, so no sheet binds the two being left.
    @ObservationIgnored private(set) var sessionPorts: AppIdentity.Ports?
    #endif
    @ObservationIgnored let notifier = Notifier()
    /// macOS: brings the main window back (set by a view that has `openWindow`).
    @ObservationIgnored var showMainWindow: (@MainActor () -> Void)?
    #if os(macOS)
    /// The device window, reported by `RootView`; nil once it is closed and released.
    @ObservationIgnored weak var mainWindow: NSWindow?
    #endif

    private static let maxLogLines = 500
    /// Notes kept in memory, by count and by bytes of text. Anyone on the network can send notes
    /// under a connected device's name (the TLS port authenticates no caller), so the list must
    /// not grow without end. The same limits as the core's own copy.
    private static let maxNotes = 1000
    private static let maxNoteBytes = 16 << 20
    /// How long the app stays reachable after it leaves the screen. iOS grants a background app
    /// roughly 30 seconds in all, with no guarantee, and suspending takes a few more (goodbyes,
    /// draining the servers), so this leaves a margin.
    static let backgroundGrace: Duration = .seconds(20)
    /// Auto-accept answers an offer within milliseconds; an offer still waiting this long after it
    /// arrived needs the user.
    private static let offerNotificationDelay: Duration = .milliseconds(750)

    init(defaults: UserDefaults = .standard) {
        let store = SettingsStore(defaults: defaults)
        let downloads = DownloadLocation(defaults: defaults)
        // The session is created with the default code but not started until `start()` has read
        // the real one; see `loadGroupCode()`.
        let settings = store.loadWithoutGroupCode()
        let autoAcceptDevices = store.loadAutoAcceptDevices()
        let hostname = DeviceHostName.current()
        self.store = store
        self.downloads = downloads
        self.settings = settings
        self.autoAcceptDevices = autoAcceptDevices
        pendingSettings = settings
        self.hostname = hostname
        downloadDirectory = downloads.url
        let configuration = settings.configuration(hostname: hostname, downloadDirectory: downloads.url,
                                                   autoAcceptDevices: autoAcceptDevices)
        #if os(iOS)
        // The share sheet sends files under this ConnectID and on these ports (vault §18.10 step 2).
        let root = try? AppGroup.root()
        let base = DefaultsStateStore(defaults: defaults)
        let stateStore: any WarpStateStore = root.map { SheetAwareStateStore(base: base, root: $0) } ?? base
        shareSheet = root.map { SheetLink(root: $0) }
        sessionPorts = AppIdentity.Ports(port: configuration.port, authPort: configuration.authPort)
        #else
        let stateStore = DefaultsStateStore(defaults: defaults)
        #endif
        session = WarpSession(configuration: configuration, store: stateStore)
        OutgoingFiles.removeLeftovers()
    }

    // MARK: Lifecycle

    /// Starts consuming events, reads the group code and then starts the session. Idempotent.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        // Old samples out of the link history, off the main thread (`LinkHistory.compact`).
        if let url = Platform.linkHistoryURL {
            Task.detached(priority: .utility) { LinkHistory(url: url).compact() }
        }
        #if os(iOS)
        outbox?.appStarted()
        shareSheet?.onWantsNetwork = { [weak self] in self?.sheetWantsNetwork() }
        #endif
        if eventTask == nil {
            let events = session.events
            eventTask = Task { [weak self] in
                for await event in events {
                    guard let self else { return }
                    self.handle(event)
                }
            }
        }
        loadGroupCodeAndStart()
        notifier.requestPermissionIfNeeded()
        #if os(macOS)
        checkDownloadAccess()
        #endif
    }

    private func loadGroupCodeAndStart() {
        groupCodeStatus = .loading
        let session = session
        enqueue { [weak self] in
            guard let self, let configuration = await self.loadGroupCode() else { return }
            await session.update(configuration: configuration)
            #if os(iOS)
            await self.startBehindSheet()
            #else
            await session.start()
            #endif
        }
    }

    /// Reads the group code off the main thread (the Keychain may be showing the user a dialog
    /// meanwhile). Returns the configuration to start with, or nil when the code is unavailable.
    private func loadGroupCode() async -> WarpConfiguration? {
        let item = store.groupCodeItem
        appendLog("Reading the group code from the Keychain")
        let outcome = await Task.detached { () -> Result<String?, KeychainError> in
            do throws(KeychainError) { return .success(try item.read()) } catch { return .failure(error) }
        }.value
        switch outcome {
        case .success(let code):
            settings.groupCode = code ?? GroupKey.insecureDefaultCode
            // A stored auto-accept is meaningless (and refused by the session) with the default code.
            if settings.usesDefaultGroupCode { settings.autoAccept = false }
            pendingSettings = settings
            groupCodeStatus = .ready
            appendLog(code == nil ? "No group code stored; using the default" : "Group code read")
            return settings.configuration(hostname: hostname, downloadDirectory: downloadDirectory,
                                          autoAcceptDevices: autoAcceptDevices)
        case .failure(let error):
            groupCodeStatus = .unreadable(error.localizedDescription)
            appendLog("Group code unavailable, not starting: \(error.localizedDescription)")
            return nil
        }
    }

    /// Stops the session and waits for it (app termination).
    func shutdown() async {
        let session = session
        await commandChain?.value
        await session.stop()
    }

    /// Restarts the session, or tries reading the group code again if that is what stopped it.
    func restart() {
        switch groupCodeStatus {
        case .loading: return
        case .unreadable: loadGroupCodeAndStart(); return
        case .ready: break
        }
        let session = session
        #if os(iOS)
        enqueue { [weak self] in
            await session.stop()
            await self?.startBehindSheet(newEpisode: true)
        }
        #else
        enqueue {
            await session.stop()
            await session.start()
        }
        #endif
    }

    /// iOS: the app went to the background. It stays reachable for `backgroundGrace`, so a
    /// transfer or message that arrives just after the user switched apps still lands (and is
    /// announced by a notification), then withdraws from the network. Transfer records are kept.
    func enterBackground() {
        guard isStarted, backgroundPhase == .foreground else { return }
        backgroundPhase = .grace
        #if os(iOS)
        // Keeps iOS from freezing the process during the grace period and the goodbyes after it.
        // Each grace period owns a fresh task: the foreground ends the previous one, and a queued
        // end only ever ends the task it was queued for (see `suspendNetwork`).
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Stay reachable") { [weak self] in
            // Out of background time early. iOS waits only a moment for this handler, so the
            // suspend is queued (it finishes after the next thaw, before any resume) and the
            // task ends now.
            self?.suspendNetwork(reason: "Background time ran out")
            self?.endBackgroundTask()
        }
        updateIdleTimer()
        outbox?.appEnteredBackground(graceEnds: .now + TimeInterval(Self.backgroundGrace.components.seconds))
        #endif
        appendLog("In the background: staying reachable for \(Self.backgroundGrace.components.seconds) seconds")
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.backgroundGrace)
            guard !Task.isCancelled else { return }
            self?.suspendNetwork(reason: "Grace period over")
        }
    }

    /// iOS: back in the foreground after `enterBackground()`.
    func enterForeground() {
        guard isStarted else { return }
        #if os(iOS)
        // Whatever the phase was: every return to the front renews the share sheet's lease on
        // the app and sends what waits, and takes up what the lease gate left (after the resume
        // queued below, which it may need).
        let wasAway = backgroundPhase != .foreground
        defer {
            updateIdleTimer()
            outbox?.appEnteredForeground()
            backInFrontForSheet(wasAway: wasAway)
        }
        #endif
        switch backgroundPhase {
        case .foreground:
            return
        case .grace:
            // Never suspended: nothing to resume.
            graceTask?.cancel()
            graceTask = nil
            backgroundPhase = .foreground
            #if os(iOS)
            endBackgroundTask()
            #endif
        case .suspended:
            backgroundPhase = .foreground
            #if os(iOS)
            // In front again: the suspend still draining in the chain needs no background time.
            endBackgroundTask()
            enqueue { [weak self] in await self?.resumeBehindSheet() }
            #else
            let session = session
            enqueue { await session.resume() }
            #endif
        }
    }

    private func suspendNetwork(reason: String) {
        guard backgroundPhase == .grace else { return }
        graceTask?.cancel()
        graceTask = nil
        backgroundPhase = .suspended
        appendLog("\(reason): leaving the network")
        #if os(iOS)
        // Shares' offers still waiting for Accept: their gates are shut and their keys cleared
        // now, synchronously; the devices are told below (decision 10).
        let withdrawals = outbox?.networkSuspended() ?? []
        // Off the network on purpose: no retry of a start that failed while a sheet ran.
        endSheetEpisode()
        #endif
        // Offers die with the session (it fails them on suspend), and their buttons with them.
        // Withdrawn here rather than from the resulting events: on the expiration path those are
        // handled only after the next thaw, if the app is not evicted first.
        for transfer in transfers.values where transfer.isIncomingOffer {
            notifier.withdrawOffer(transfer.id)
        }
        // A receive still running is about to be cut off; tell the user now, while we can.
        for transfer in transfers.values where transfer.direction == .incoming && transfer.state == .transferring {
            unseenReceived[transfer.id.peer, default: []].insert(transfer.id)
            notifier.postFailed(transfer, reason: "Stopped when \(Platform.appName) went to the background. "
                                + "Ask \(transfer.peerName) to send it again.")
        }
        let session = session
        #if os(iOS)
        // While the links are still up, so that each device's row reads "cancelled by sender".
        // On the expiration path this runs only after the next thaw, when the row has usually died
        // with the connection ("Connection has been lost"); the keys are cleared either way.
        if !withdrawals.isEmpty { enqueue { [weak self] in _ = await self?.withdrawQueued(withdrawals) } }
        enqueue { [weak self] in
            await session.suspend()
            // The outbox offers nothing until now, even if the app is in front again: the resume
            // waits behind this, and an offer made before it would be cut off (decision 10).
            await self?.outbox?.networkLeft()
            // The ports are free: a share sheet waiting for them sends from there.
            await self?.shareSheet?.postLeftNetwork()
        }
        let task = backgroundTask
        enqueue { [weak self] in await self?.endBackgroundTask(ifStill: task) }
        #else
        enqueue { await session.suspend() }
        #endif
    }

    #if os(iOS)
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Ends `task` if it is still the one held: by the time a queued end runs, the app may have
    /// come back and left again, and the task held then belongs to the new grace period.
    private func endBackgroundTask(ifStill task: UIBackgroundTaskIdentifier) {
        guard task != .invalid, backgroundTask == task else { return }
        endBackgroundTask()
    }
    #endif

    /// The app came to the front or left it.
    func setAppActive(_ active: Bool) {
        guard active != isAppActive else { return }
        isAppActive = active
        markSelectedSeenIfVisible()
        #if os(iOS)
        updateIdleTimer()
        #endif
    }

    /// macOS: the device window was shown, hidden, minimised, covered or closed.
    func mainWindowVisibilityChanged() {
        markSelectedSeenIfVisible()
    }

    private func markSelectedSeenIfVisible() {
        if let selectedPeer, isOnScreen(selectedPeer) { markSeen(selectedPeer) }
    }

    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = commandChain
        commandChain = Task {
            await previous?.value
            await work()
        }
    }

    // MARK: Events

    private func handle(_ event: WarpEvent) {
        #if os(iOS)
        // First: a shared job's folder must be settled before its grant is released below.
        outbox?.handle(event)
        defer {
            switch event {
            case .transfer, .transferRemoved: updateIdleTimer()
            default: break
            }
        }
        #endif
        switch event {
        case .status(let newStatus):
            status = newStatus
            if case .starting = newStatus {
                // Once running, the session tries every device it knows again, gone ones too.
                rechecking = Dictionary(uniqueKeysWithValues: peers.values
                    .filter { $0.state == .offline || rechecking[$0.id] != nil }
                    .map { ($0.id, 0) })
            }
            if case .running = newStatus {
                if runningSince == nil { runningSince = .now }
            } else {
                runningSince = nil
            }
            #if os(iOS)
            followStartForSheet(newStatus)
            #endif

        case .peer(let peer):
            let old = peers[peer.id]
            let isNew = old == nil
            peers[peer.id] = peer
            recheck(peer, from: old?.state)
            if peer.state.isStruggling {
                if strugglingSince[peer.id] == nil { strugglingSince[peer.id] = .now }
            } else {
                strugglingSince[peer.id] = nil
            }
            // A page selected before its device was known (a notification tapped at launch)
            // shows the device now.
            if isNew, peer.id == selectedPeer { markSelectedSeenIfVisible() }

        case .peerRemoved(let id):
            peers[id] = nil
            strugglingSince[id] = nil
            unread[id] = nil
            unseenReceived[id] = nil
            unseenUndelivered[id] = nil
            rechecking[id] = nil
            // After every event the session emitted before the forget, so no older snapshot can
            // bring the row back; a `.peer` from here on is the device coming back.
            if let shares = forgetting.removeValue(forKey: id) { purge(id, shares: shares) }

        case .transfer(let transfer):
            let old = transfers[transfer.id]?.state
            transfers[transfer.id] = transfer
            if transfer.direction == .outgoing, OutgoingFiles.isDone(transfer.state) {
                outgoing.release(transfer.id)
            }
            if transfer.direction == .outgoing, old?.isActive ?? true, Self.endedUndelivered(transfer.state),
               !isOnScreen(transfer.id.peer) {
                unseenUndelivered[transfer.id.peer, default: []].insert(transfer.id)
            }
            if transfer.direction == .incoming {
                incomingChanged(from: old, to: transfer)
            }

        case .transferRemoved(let id):
            transfers[id] = nil
            outgoing.release(id)
            forgetUnseen(id)
            notifier.withdrawOffer(id)

        case .text(let note):
            receive(NoteItem(note))

        case .log(let line):
            appendLog(line)
        }
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > Self.maxLogLines {
            logLines.removeFirst(logLines.count - Self.maxLogLines)
        }
    }

    private func receive(_ note: NoteItem) {
        if note.direction == .outgoing,
           let index = notes.lastIndex(where: { $0.isLocalEcho && $0.peer == note.peer && $0.text == note.text }) {
            notes[index] = note
            return
        }
        keep(note)
        if note.direction == .incoming, !isOnScreen(note.peer) {
            unread[note.peer, default: 0] += 1
            notifier.postText(note, from: peers[note.peer]?.title ?? "A nearby device")
        }
    }

    /// Notifications and the "new" count for an incoming transfer whose state changed.
    private func incomingChanged(from old: TransferState?, to transfer: TransferSnapshot) {
        let id = transfer.id
        let wasWaiting = old == .waitingForPermission
        switch transfer.state {
        case .waitingForPermission:
            guard !wasWaiting else { return }
            if old != nil {
                // The sender is offering a failed or stopped transfer again: its old result is
                // no longer news, and the new offer is counted as an offer.
                forgetUnseen(id)
                notifier.withdrawResult(id)
            }
            Task { [weak self] in
                try? await Task.sleep(for: Self.offerNotificationDelay)
                guard let self, let current = self.transfers[id], current.state == .waitingForPermission,
                      self.backgroundPhase != .suspended, !self.isOnScreen(id.peer) else { return }
                self.notifier.postOffer(current)
            }

        case .finished, .finishedWithWarning:
            if wasWaiting { notifier.withdrawOffer(id) }
            guard old?.isActive ?? true, !isOnScreen(id.peer) else { return }
            unseenReceived[id.peer, default: []].insert(id)
            notifier.postReceived(transfer)

        case .failed(let reason):
            if wasWaiting { notifier.withdrawOffer(id) }
            // A receive cut short by our own suspension was announced by `suspendNetwork`.
            guard old == .transferring, backgroundPhase != .suspended, !isOnScreen(id.peer) else { return }
            unseenReceived[id.peer, default: []].insert(id)
            notifier.postFailed(transfer, reason: reason)

        default:
            // Accepted, declined, withdrawn or stopped: an offer notification would be stale.
            if wasWaiting { notifier.withdrawOffer(id) }
        }
    }

    private func forgetUnseen(_ id: TransferID) {
        unseenReceived[id.peer]?.remove(id)
        if unseenReceived[id.peer]?.isEmpty == true { unseenReceived[id.peer] = nil }
        unseenUndelivered[id.peer]?.remove(id)
        if unseenUndelivered[id.peer]?.isEmpty == true { unseenUndelivered[id.peer] = nil }
    }

    /// The user is looking at this device's page.
    private func markSeen(_ peer: ConnectID) {
        unread[peer] = nil
        unseenReceived[peer] = nil
        unseenUndelivered[peer] = nil
        notifier.withdrawAll(from: peer)
    }

    /// A send that ended without its files arriving, other than by the user's own hand: the user
    /// may think it went through.
    private static func endedUndelivered(_ state: TransferState) -> Bool {
        switch state {
        case .failed, .cancelledByReceiver, .stoppedByReceiver: true
        default: false
        }
    }

    /// Follows a device in `rechecking` through the session's new attempts on it. It leaves the set
    /// once it settles, or once the session goes on trying it after two failures: by then a device
    /// that discovery no longer lists is offline again (`runConnection`), so this one is back.
    private func recheck(_ peer: PeerSnapshot, from old: PeerState?) {
        guard let failures = rechecking[peer.id] else { return }
        switch peer.state {
        case .unreachable:
            if case .unreachable? = old { return }
            rechecking[peer.id] = failures + 1
        case .connecting:
            if failures >= 2 { rechecking[peer.id] = nil }
        default:
            rechecking[peer.id] = nil
        }
    }

    // MARK: Queries

    /// Online first, then the ones still trying, then the rest; alphabetical within each group.
    var sortedPeers: [PeerSnapshot] {
        peers.values.sorted {
            ($0.state.sortRank, $0.title.localizedLowercase, $0.id.rawValue)
                < ($1.state.sortRank, $1.title.localizedLowercase, $1.id.rawValue)
        }
    }

    /// The devices the device list shows: `sortedPeers` without the ones that left the network
    /// (nothing can be sent to them), unless the user wants those. One that left stays while
    /// something on its page is new to the user, and while it is selected, so the page being read
    /// is not pulled away. Hidden devices keep their notes and transfers.
    var visiblePeers: [PeerSnapshot] {
        // The pending value: the toggle shows at once, not when its save comes up in the chain.
        guard !pendingSettings.showOfflineDevices else { return sortedPeers }
        return sortedPeers.filter { peer in
            // Tried again only because the session started: still gone until shown otherwise.
            guard peer.state == .offline || rechecking[peer.id] != nil else { return true }
            return peer.id == selectedPeer || attentionCount(for: peer.id) > 0 || unseenUndelivered[peer.id] != nil
        }
    }

    /// Newest first, both directions.
    func transfers(with peer: ConnectID) -> [TransferSnapshot] {
        transfers.values.filter { $0.id.peer == peer }.sorted { $0.startedAt > $1.startedAt }
    }

    func notes(with peer: ConnectID) -> [NoteItem] {
        notes.filter { $0.peer == peer }
    }

    func pendingOffers(from peer: ConnectID) -> Int {
        transfers.values.count { $0.id.peer == peer && $0.isIncomingOffer }
    }

    /// What a device row's badge counts: offers to answer, plus messages and received items
    /// the user has not looked at yet.
    func attentionCount(for peer: ConnectID) -> Int {
        (unread[peer] ?? 0) + pendingOffers(from: peer) + (unseenReceived[peer]?.count ?? 0)
    }

    var pendingOfferCount: Int { transfers.values.count(where: \.isIncomingOffer) }

    var unseenReceivedCount: Int { unseenReceived.values.reduce(0) { $0 + $1.count } }

    /// Something in the app wants the user: an offer, a message or a received item not seen yet.
    var needsAttention: Bool {
        pendingOfferCount > 0 || unseenReceivedCount > 0 || unread.values.contains { $0 > 0 }
    }

    /// The user can see this device's page right now: it is the selected device, it is known
    /// (otherwise the detail shows a placeholder), the app is frontmost and its window is visible.
    ///
    /// Not derived from the page's onAppear/onDisappear: in a collapsed NavigationSplitView on
    /// iOS 27.2 every page opened after the first Back gets both in the same millisecond while it
    /// stays on screen. The List selection binding, though, goes to nil when the page is popped,
    /// so on iPhone the selection tracks the page; on iPad and macOS the selected device's detail
    /// is always shown.
    func isOnScreen(_ peer: ConnectID) -> Bool {
        isAppActive && isMainWindowVisible && selectedPeer == peer && peers[peer] != nil
    }

    /// macOS: the device window is open, not minimised, and at least partly uncovered. iOS has a
    /// single scene, whose visibility `isAppActive` already covers.
    var isMainWindowVisible: Bool {
        #if os(macOS)
        guard let mainWindow else { return false }
        return mainWindow.isVisible && !mainWindow.isMiniaturized && mainWindow.occlusionState.contains(.visible)
        #else
        true
        #endif
    }

    var onlineCount: Int { peers.values.count { $0.state == .online } }

    /// The default code is in use, as opposed to merely not having been read yet.
    var showsDefaultCodeWarning: Bool { groupCodeStatus == .ready && settings.usesDefaultGroupCode }

    var hasFinishedTransfers: Bool { transfers.values.contains { !$0.state.isActive } }

    var isRunning: Bool {
        if case .running = status { true } else { false }
    }

    /// Whether Start or Try Again applies: the cases where the status banner offers one. Never
    /// while the service runs or starts, so it cannot cut a transfer.
    var canStartService: Bool {
        switch groupCodeStatus {
        case .loading: return false
        case .unreadable: return true
        case .ready: break
        }
        guard sheetWait == nil else { return false }
        switch status {
        case .stopped, .failed, .localNetworkDenied: return true
        case .starting, .running: return false
        }
    }

    /// Offers from `peer` waiting for an answer, oldest first.
    func waitingOffers(from peer: ConnectID) -> [TransferSnapshot] {
        transfers.values.filter { $0.id.peer == peer && $0.isIncomingOffer }.sorted { $0.startedAt < $1.startedAt }
    }

    /// Transfers with `peer` that Stop (or, for a send still waiting, Cancel) applies to: active
    /// and not an offer to us, which is answered instead. Oldest first.
    func stoppableTransfers(with peer: ConnectID) -> [TransferSnapshot] {
        transfers.values.filter { $0.id.peer == peer && $0.state.isActive && !$0.isIncomingOffer }
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// Forget Device applies: the device is known and not online, and nothing with it is running
    /// (`forgetBlocker`).
    func canForget(_ peer: ConnectID) -> Bool {
        peers[peer] != nil && forgetBlocker(peer) == nil
    }

    /// Why `peer` cannot be forgotten now; nil if it can. Forgetting must not stop a transfer
    /// without saying so, and the session refuses an online device (`WarpSession.forget`).
    private func forgetBlocker(_ peer: ConnectID) -> String? {
        if peers[peer]?.state == .online { return "it is online again" }
        return busyReason(peer)
    }

    /// Why Reconnect is not offered for `peer` now; nil if it is: the device is known and not
    /// online, and nothing with it is running or ending, as for Forget Device
    /// (`DeviceActions.reconnectBlocker`). Reconnect closes the device's channel, which cuts a
    /// receive running over it and fails the offers waiting on it.
    func reconnectBlocker(_ peer: ConnectID) -> String? {
        guard let state = peers[peer]?.state else { return "the device is not known" }
        return DeviceActions.reconnectBlocker(state: state, busy: busyReason(peer))
    }

    /// A transfer with `peer` is active, or on iOS a share for it is being claimed, offered or
    /// sent (`DeviceActions.busyReason`).
    private func busyReason(_ peer: ConnectID) -> String? {
        #if os(iOS)
        let shareBeingSent = outbox?.canForget(peer) == false
        #else
        let shareBeingSent = false
        #endif
        return DeviceActions.busyReason(with: peer, transfers: transfers.values, shareBeingSent: shareBeingSent)
    }

    /// A guess that Local Network access is denied or blocked; `now` comes from a timeline view.
    func networkHint(at now: Date) -> NetworkHint? {
        guard case .running = status else { return nil }
        if peers.values.contains(where: { $0.state.isReachable }) { return nil }
        if let earliest = strugglingSince.values.min(), now.timeIntervalSince(earliest) >= 20 {
            return .peersUnreachable
        }
        if peers.isEmpty, let since = runningSince, now.timeIntervalSince(since) >= 30 {
            return .nothingFound
        }
        return nil
    }

    // MARK: Intents

    func select(_ peer: ConnectID?) {
        selectedPeer = peer
        markSelectedSeenIfVisible()
    }

    /// Opens a device's page (a notification was tapped), closing sheets that would cover it.
    func show(_ peer: ConnectID) {
        showMainWindow?()
        revealRequest += 1
        select(peer)
    }

    /// The user answered a notification.
    func handle(_ answer: NotificationAnswer) async {
        #if os(iOS)
        if let job = answer.outboxJob {
            outbox?.open(job)
            return
        }
        #endif
        guard let peer = answer.peer else { return }
        switch answer.kind {
        case .open:
            show(peer)
        case .accept:
            if let id = answer.transfer { await session.accept(id) }
            show(peer)
        case .decline:
            // May run with the app in the background: finish before telling the system we are done.
            if let id = answer.transfer { await session.decline(id) }
        }
    }

    /// Offers files to a peer. See `OutgoingFiles` for how their security scope is kept open.
    func send(_ urls: [URL], to peer: ConnectID, temporaryItems: [URL] = []) {
        guard !urls.isEmpty else { return }
        #if os(iOS)
        outbox?.peerUsed(peer)
        #endif
        let grant = OutgoingFiles.Grant.begin(urls, temporaryItems: temporaryItems)
        let session = session
        Task {
            do {
                let id = try await session.send(urls, to: peer)
                outgoing.hold(grant, for: id)
                // The transfer may already have ended while `send` was returning.
                if let state = transfers[id]?.state, OutgoingFiles.isDone(state) {
                    outgoing.release(id)
                }
            } catch {
                grant.end()
                report(error, title: "Could Not Send")
            }
        }
    }

    /// Returns whether the note went out, so the composer knows to clear itself.
    func sendText(_ text: String, to peer: ConnectID) async -> Bool {
        let sentAt = Date.now
        do {
            try await session.sendText(text, to: peer)
        } catch {
            report(error, title: "Could Not Send Message")
            return false
        }
        let echoed = notes.contains {
            $0.direction == .outgoing && $0.peer == peer && $0.text == text && $0.date >= sentAt.addingTimeInterval(-1)
        }
        if !echoed { keep(NoteItem(sent: text, to: peer)) }
        #if os(iOS)
        outbox?.peerUsed(peer)
        #endif
        return true
    }

    /// Appends `note`, forgetting the oldest notes beyond `maxNotes` or `maxNoteBytes`.
    private func keep(_ note: NoteItem) {
        notes.append(note)
        trimNotes()
    }

    private func trimNotes() {
        var bytes = notes.reduce(0) { $0 + $1.text.utf8.count }
        var drop = 0
        while drop < notes.count - 1, notes.count - drop > Self.maxNotes || bytes > Self.maxNoteBytes {
            bytes -= notes[drop].text.utf8.count
            drop += 1
        }
        notes.removeFirst(drop)
    }

    func accept(_ id: TransferID) {
        let session = session
        Task { await session.accept(id) }
    }

    func decline(_ id: TransferID) {
        let session = session
        Task { await session.decline(id) }
    }

    func cancel(_ id: TransferID) {
        #if os(iOS)
        // A share's re-offer that is still building its plan (`OutboxCoordinator.mayCancel`).
        guard outbox?.mayCancel(id) != false else { return }
        #endif
        let session = session
        Task { await session.cancel(id) }
    }

    func retry(_ id: TransferID) {
        let session = session
        Task {
            do { try await session.retry(id) } catch { report(error, title: "Could Not Retry") }
        }
    }

    func remove(_ id: TransferID) {
        transfers[id] = nil
        outgoing.release(id)
        forgetUnseen(id)
        let session = session
        Task { await session.remove(id) }
    }

    func clearFinished() {
        for (id, transfer) in transfers where !transfer.state.isActive {
            transfers[id] = nil
            outgoing.release(id)
            forgetUnseen(id)
        }
        let session = session
        Task { await session.clearFinished() }
    }

    /// Throws so the manual-connect sheet can show the error in place.
    func connect(toAddress address: String) async throws {
        try await session.connect(toAddress: address)
    }

    /// Ignored while `reconnectBlocker` stands in the way, whichever place offered it: the views
    /// only hide or disable the action, and a menu item can still fire after the state changed.
    func reconnect(_ peer: ConnectID) {
        guard reconnectBlocker(peer) == nil else { return }
        let session = session
        Task { await session.reconnect(peer) }
    }

    /// Refresh Devices: the session asks the network again and dials every device that is not
    /// online (`WarpSession.refreshPeers`, which ignores a repeat within 2 s). Devices that had
    /// left stay hidden while they are tried again, as after a start (`rechecking`). Takes at
    /// least a second, so that pull to refresh shows its spinner.
    func refreshDevices() async {
        guard isRunning, backgroundPhase == .foreground else { return }
        let started = ContinuousClock.now
        let gone = peers.values.filter { $0.state == .offline && rechecking[$0.id] == nil }.map(\.id)
        for id in gone { rechecking[id] = 0 }
        if !(await session.refreshPeers()) {
            // No new attempt is coming.
            for id in gone where rechecking[id] == 0 { rechecking[id] = nil }
        }
        try? await Task.sleep(until: started + .seconds(1), clock: .continuous)
    }

    /// Asks the user to confirm Forget Device (`forgetRequest`).
    func requestForget(_ peer: ConnectID) {
        guard canForget(peer), let snapshot = peers[peer] else { return }
        #if os(iOS)
        let shares = outbox?.queuedShares(for: peer) ?? []
        #else
        let shares: [UUID] = []
        #endif
        forgetRequest = ForgetRequest(peer: peer, title: snapshot.title, shares: shares)
    }

    /// The user confirmed: the session forgets the device, and once it reports it removed, so
    /// does the app (`purge`). Received files stay. A device still on the network may come back.
    func forget(_ request: ForgetRequest) {
        forgetRequest = nil
        if let reason = forgetBlocker(request.peer) {
            report("“\(request.title)” was not forgotten: \(reason).", title: "Device Not Forgotten")
            return
        }
        forgetting[request.peer] = request.shares
        let session = session
        Task {
            guard !(await session.forget(request.peer)) else { return }
            forgetting[request.peer] = nil
            report("“\(request.title)” was not forgotten: it is online again, or a transfer with it is still ending.",
                   title: "Device Not Forgotten")
        }
    }

    /// What the app keeps of a device the user forgot: its transfers (the session has removed
    /// them already), its messages, its counts and notifications, its "Accept automatically"; on
    /// iOS also its entry in the share sheet's list and the shares the user agreed to delete.
    private func purge(_ peer: ConnectID, shares: [UUID]) {
        for id in transfers.keys where id.peer == peer {
            transfers[id] = nil
            outgoing.release(id)
            notifier.withdrawOffer(id)
        }
        notes.removeAll { $0.peer == peer }
        unread[peer] = nil
        unseenReceived[peer] = nil
        unseenUndelivered[peer] = nil
        rechecking[peer] = nil
        strugglingSince[peer] = nil
        notifier.withdrawAll(from: peer)
        setAutoAccept(false, for: peer)
        if let url = Platform.linkHistoryURL {
            let id = peer.rawValue
            Task.detached(priority: .utility) { LinkHistory(url: url).remove(peer: id) }
        }
        if selectedPeer == peer { select(nil) }
        #if os(iOS)
        outbox?.forgetDevice(peer, shares: shares)
        #endif
    }

    /// Clears the messages with a device (its received-items count is separate).
    func clearNotes(with peer: ConnectID) {
        notes.removeAll { $0.peer == peer }
        unread[peer] = nil
    }

    #if os(iOS)
    // MARK: Shares (iOS)

    /// Once, by the app delegate, before launch finishes.
    func attachOutbox(_ coordinator: OutboxCoordinator) {
        outbox = coordinator
    }

    /// Offers a queued share's items and returns the transfer's id. Like `send`, but the outbox
    /// coordinator needs the id and the error. The grant has no temporary items: the job folder
    /// belongs to the outbox, and the coordinator deletes it when the job is done. `mayStart` is
    /// the core's: the coordinator's `OfferGate`, which refuses a pull once the offer is withdrawn.
    func sendQueued(_ urls: [URL], to peer: ConnectID, options: SendOptions,
                    mayStart: (@Sendable () -> Bool)? = nil) async throws(QueuedSendError) -> TransferID {
        let grant = OutgoingFiles.Grant.begin(urls)
        let calledAt = Date.now
        do {
            let id = try await session.send(urls, to: peer, options: options, mayStart: mayStart)
            hold(grant, for: id)
            return id
        } catch {
            // `send` can fail after making the record: a file it cannot read, or an offer the
            // device did not answer. The job goes back to the queue, so its record goes too
            // (Retry on it would read files that moved), but its key is kept: the offer may
            // have reached the device under it.
            //
            // The core does not say which record it made, and a picker send to the same device
            // may have started and ended meanwhile. So the names must match as well, and the
            // earliest match is taken: this call made its record before any send started after
            // it. (String equality ignores the core's NFC rewrite of the names.)
            //
            // Only a failed offer call can leave a record the device has acted on: an
            // auto-accepting receiver may start pulling before the call returns, and the call
            // then marks nothing. A record it did not mark failed is pulling, or was pulled,
            // declined or stopped: it is this job's transfer, as after a successful call, and
            // requeueing the job would move its files from under the pull.
            let offerCallFailed = if case .rpcFailed? = error as? WarpError { true } else { false }
            let names = urls.map(\.lastPathComponent)
            let left = await session.transfers().first {
                $0.direction == .outgoing && $0.id.peer == peer && (offerCallFailed || !$0.state.isActive)
                    && $0.startedAt >= calledAt && $0.topLevelNames == names
                    && (options.reuseKey == nil || $0.id.key == options.reuseKey)
            }
            if let left, offerCallFailed, !left.state.isFailed {
                hold(grant, for: left.id)
                return left.id
            }
            grant.end()
            if let left { await forgetQueuedRecord(left.id) }
            throw QueuedSendError(underlying: error, key: left?.id.key)
        }
    }

    /// The grant of a queued share's transfer, released at once if it has ended already.
    private func hold(_ grant: OutgoingFiles.Grant, for id: TransferID) {
        outgoing.hold(grant, for: id)
        // The transfer may already have ended while `send` was returning.
        if let state = transfers[id]?.state, OutgoingFiles.isDone(state) {
            outgoing.release(id)
        }
    }

    /// Offers a queued share's ended transfer again, under its key.
    func retryQueued(_ id: TransferID) async throws {
        try await session.retry(id)
    }

    /// Withdraws queued shares' offers as the app leaves the network (decision 10), all at once,
    /// each waiting at most `OutboxCoordinator.withdrawRPC` for its device to hear of it, so the
    /// step takes about that long however many there are. No pull of these can start (their gates
    /// said so), so a cancel only withdraws. Not through `cancel(_:)` and its `mayCancel` guard: a
    /// retry still building its plan is withdrawn as well, and the core then never offers it.
    ///
    /// Returns each record's final state as the session has it (none for a record it no longer
    /// holds). One that had ended already is left as it is: declined, it was declined first.
    @discardableResult
    func withdrawQueued(_ ids: [TransferID]) async -> [TransferID: TransferState] {
        let session = session
        let bound = OutboxCoordinator.withdrawRPC
        return await withTaskGroup(of: (TransferID, TransferState?).self) { group in
            for id in ids {
                group.addTask { (id, await session.cancel(id, rpcTimeout: bound)) }
            }
            var ended: [TransferID: TransferState] = [:]
            for await (id, state) in group {
                ended[id] = state
            }
            return ended
        }
    }

    /// A queued share's text: like `sendText`, but the error goes to the caller, which tells a
    /// refusal before the call from a failure after it.
    func sendQueuedText(_ text: String, to peer: ConnectID) async throws {
        let sentAt = Date.now
        try await session.sendText(text, to: peer)
        let echoed = notes.contains {
            $0.direction == .outgoing && $0.peer == peer && $0.text == text && $0.date >= sentAt.addingTimeInterval(-1)
        }
        if !echoed { keep(NoteItem(sent: text, to: peer)) }
    }

    /// Adds a message the share sheet sent by itself, once: false if a note with this id is here.
    /// In date order, since a device page lists notes in the order they are kept.
    @discardableResult
    func addNoteSentFromShare(id: UUID, text: String, to peer: ConnectID, date: Date) -> Bool {
        guard !notes.contains(where: { $0.id == id }) else { return false }
        let index = notes.lastIndex { $0.date <= date }.map { $0 + 1 } ?? 0
        notes.insert(NoteItem(id: id, sent: text, to: peer, date: date), at: index)
        trimNotes()
        return true
    }

    /// Drops the record of a share whose job left sending/, and waits for the session to.
    func forgetQueuedRecord(_ id: TransferID) async {
        transfers[id] = nil
        outgoing.release(id)
        forgetUnseen(id)
        await session.remove(id)
    }

    /// Shows the device list, where waiting shares are listed first (a notification was tapped).
    func showDeviceList() {
        revealRequest += 1
        select(nil)
    }

    /// Keeps the screen on while the app is in front and an outgoing transfer is being prepared,
    /// waits for Accept or runs: the phone locking suspends the app, and that kills the offer.
    private func updateIdleTimer() {
        let keepAwake = isAppActive && backgroundPhase == .foreground
            && transfers.values.contains { $0.direction == .outgoing && $0.state.isActive }
        if UIApplication.shared.isIdleTimerDisabled != keepAwake {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
    }

    // MARK: A share sheet on this app's ports (iOS)

    // A share sheet may send files itself while the app is unreachable, with a short-lived session
    // under this app's ConnectID on its two ports (vault §18.10 step 2). The ports are the lock:
    // whichever binds second fails. The app never starts its session while the sheet's lease is
    // live, and retries a start that failed while a sheet may still hold the ports. The decisions
    // are `AppStartGate`'s; this is the glue.

    /// In front: not in the background, nor launched there (to answer a notification) while
    /// `backgroundPhase` still says foreground.
    private var isInFront: Bool {
        backgroundPhase == .foreground && UIApplication.shared.applicationState != .background
    }

    /// `session.start()` behind the lease gate. In the command chain.
    ///
    /// - Parameter newEpisode: the user's own try (Try Again, Start): whatever the last attempt
    ///   waited or retried, this one starts afresh.
    private func startBehindSheet(newEpisode: Bool = false) async {
        if newEpisode { endSheetEpisode() }
        guard await yieldToSheet() else {
            deferStart(.start)
            return
        }
        // Whatever the gate left for the next foreground is done here. A resume it left
        // (`resumeBehindSheet`) leaves the session marked suspended, and a session started like
        // that ignores the next suspend: it would stay bound and announced while iOS freezes the
        // app. resume() does nothing unless the session is suspended, start() nothing while it
        // runs.
        deferredStart = nil
        await session.resume()
        await session.start()
    }

    /// `session.resume()` behind the lease gate. In the command chain.
    private func resumeBehindSheet() async {
        guard await yieldToSheet() else {
            deferStart(.resume)
            return
        }
        await session.resume()
    }

    /// A share sheet asks for the network (sheet.wants-network): this app, in its grace period, is
    /// all that keeps a share of files from going from the sheet, which otherwise ends with "Tap
    /// the notification to send". With nothing in flight the app leaves now, decision 10's
    /// withdrawals included, and `suspendNetwork` posts app.left-network once the session has
    /// stopped. Busy or in front (an iPad in Split View), it stays and says nothing: the sheet's
    /// wait runs out and the share waits for a tap, as before. Off the network already, it says so
    /// behind any suspend still in the command chain. Suspended this way, the app resumes on its
    /// next foreground, as after its grace period.
    private func sheetWantsNetwork() {
        let phase: Presence.Phase = switch backgroundPhase {
        case .foreground: .foreground
        case .grace: .grace
        case .suspended: .suspended
        }
        let busy: String? = if transfers.values.contains(where: { $0.state.isActive }) {
            "a transfer is under way"
        } else if outbox?.isSendingShare == true {
            "a share is being sent"
        } else {
            nil
        }
        switch ShareRouting.appAnswer(phase: phase, busy: busy) {
        case .leave:
            suspendNetwork(reason: "A share sheet asked for the network")
        case .alreadyLeft:
            appendLog("A share sheet asked for the network; off it already")
            enqueue { [weak self] in await self?.shareSheet?.postLeftNetwork() }
        case .stay(let why):
            appendLog("A share sheet asked for the network; staying: \(why)")
        }
    }

    /// Before every start of the session, in the command chain (coexistence point 4). While a
    /// share sheet holds a live lease, it is sending files on this app's ports: ask for them
    /// (net.wanted: a sheet still connecting or waiting for an Accept hands its share to the app
    /// at once, one whose receiver is pulling finishes, about 20 s at most), show how far it is,
    /// and wait, looking every 250 ms and at once on net.released, for at most 60 s. Then start;
    /// the bind decides (`followStartForSheet`). The app asks again every second while the lease
    /// stays live, and at a start made anyway (so before each retry too): one post can go unheard
    /// (`AppStartGate.asksForNetwork`).
    ///
    /// False when the app left the front during the wait: nothing starts in the background
    /// because of a wait, so the caller leaves the start to the next foreground. Leaving ends the
    /// wait within one look, so a suspend queued behind it is not held up.
    private func yieldToSheet() async -> Bool {
        guard let shareSheet else { return true }
        var waited = false
        defer { showSheetWait(startGate.failingSince == nil ? nil : AppStartGate.lettingGoLine) }
        while true {
            switch startGate.beforeStart(lease: shareSheet.lease(), now: .now, currentBoot: shareSheet.boot) {
            case .start:
                if waited { appendLog("The share sheet let go of the network") }
                return true
            case .startAnyway(let lease):
                // The bind that follows fails while the sheet holds the ports: once more, in case
                // it has not heard.
                if startGate.asksForNetwork(lease: lease, now: .now) { shareSheet.askForNetwork() }
                appendLog("The share sheet still holds the network after \(DirectFileLimits.appWait.components.seconds) "
                          + "seconds; starting anyway")
                return true
            case .wait(let lease):
                guard isInFront, !Task.isCancelled else {
                    appendLog("Left the front while waiting for the share sheet; starting when back")
                    startGate.reset()
                    return false
                }
                if !waited {
                    appendLog("A share sheet is sending files on this app's ports; waiting for it")
                    waited = true
                }
                if startGate.asksForNetwork(lease: lease, now: .now) { shareSheet.askForNetwork() }
                showSheetWait(AppStartGate.finishingLine(lease))
                await shareSheet.pause(upTo: DirectFileLimits.appPoll)
            }
        }
    }

    /// Follows the session's state: once it runs the episode is over, and a start that failed
    /// may be a share sheet still holding the ports.
    private func followStartForSheet(_ status: ServiceStatus) {
        switch status {
        case .running: endSheetEpisode()
        case .failed: startFailedBehindSheet()
        default: break
        }
    }

    /// A start ended `.failed`. If a share sheet held the ports in the last 2 minutes, it may
    /// still hold them (frozen while bound, or not yet closed): try again after 2, 4, 8… s while
    /// in front, until 60 s after the first failure. Otherwise, or after that, the failed state
    /// stays, with Try Again.
    private func startFailedBehindSheet() {
        guard let shareSheet else { return }
        startRetry?.cancel()
        startRetry = nil
        let decision = startGate.startFailed(lease: shareSheet.lease(), inFront: isInFront, now: .now,
                                             currentBoot: shareSheet.boot)
        switch decision {
        case .giveUp:
            if sheetWait != nil { appendLog("The network is still taken; not trying again by itself") }
            showSheetWait(nil)
        case .retry(let delay):
            let (seconds, fraction) = delay.components
            appendLog("Could not start while a share sheet may hold the network; trying again in "
                      + "\(seconds + (fraction > 0 ? 1 : 0)) seconds")
            showSheetWait(AppStartGate.lettingGoLine)
            startRetry = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                self.startRetry = nil
                self.enqueue { [weak self] in await self?.retryStartBehindSheet() }
            }
        }
    }

    /// A retry, in the command chain: only of a start that is still failed (Try Again, a resume
    /// or a settings change may have started it meanwhile), and only in front.
    private func retryStartBehindSheet() async {
        guard case .failed = status else { return }
        guard isInFront else {
            endSheetEpisode()
            return
        }
        appendLog("Starting again")
        await startBehindSheet()
    }

    /// Back in front: the start the lease gate left for now. Or, back from the background (not
    /// merely active again) with a session that failed to start meanwhile, a series of retries,
    /// as for a failure in front.
    private func backInFrontForSheet(wasAway: Bool) {
        if let deferred = deferredStart {
            deferredStart = nil
            enqueue { [weak self] in await self?.runDeferredStart(deferred) }
        } else if wasAway, case .failed = status, startRetry == nil {
            startFailedBehindSheet()
        }
    }

    private func runDeferredStart(_ deferred: DeferredStart) async {
        guard await yieldToSheet() else {
            deferStart(deferred)
            return
        }
        // A session suspended meanwhile must be resumed before it starts: a started session still
        // marked suspended would ignore the next suspend.
        await session.resume()
        if deferred == .start { await session.start() }
    }

    private func deferStart(_ deferred: DeferredStart) {
        deferredStart = deferredStart == .start ? .start : deferred
    }

    /// Ends the episode: no retry pending, no line shown, and the next wait starts afresh.
    private func endSheetEpisode() {
        startRetry?.cancel()
        startRetry = nil
        startGate.reset()
        showSheetWait(nil)
    }

    private func showSheetWait(_ line: String?) {
        if sheetWait != line { sheetWait = line }
    }
    #endif

    // MARK: Settings

    /// Saves and applies what the user changed: the fields where `edited` differs from `base`, the
    /// settings the edit started from. Runs in the command chain, one change at a time, because a
    /// new group code goes to the Keychain first, which can wait on a system dialog; the change is
    /// merged into the settings current at that point, not into `base`.
    func apply(_ edited: AppSettings, since base: AppSettings) {
        guard groupCodeStatus == .ready else { return }
        if edited.groupCode != base.groupCode { groupCodeSaveError = nil }
        let patch = SettingsPatch(edited: edited, base: base)
        queuedPatches.append(patch)
        pendingSettings = pendingSettings.merging(edited, since: base)
        enqueue { [weak self] in await self?.commit(patch) }
    }

    /// "Accept automatically" on a device's page: saved at once, and given to the session in the
    /// command chain, so it lands after any configuration queued before it. The session applies
    /// it to offers that arrive from then on (`WarpSession.setAutoAcceptPeers`).
    func setAutoAccept(_ on: Bool, for peer: ConnectID) {
        guard autoAcceptDevices.contains(peer) != on else { return }
        if on { autoAcceptDevices.insert(peer) } else { autoAcceptDevices.remove(peer) }
        store.saveAutoAcceptDevices(autoAcceptDevices)
        let session = session
        enqueue { [weak self] in
            guard let devices = await self?.autoAcceptDevices else { return }
            await session.setAutoAcceptPeers(devices)
        }
    }

    /// Sets "Show offline devices" from outside the settings form (the device list), as a patch
    /// like the form's toggle. The session does not use it, so it is not restarted.
    func setShowsOfflineDevices(_ show: Bool) {
        var edited = pendingSettings
        edited.showOfflineDevices = show
        apply(edited, since: pendingSettings)
    }

    private func commit(_ patch: SettingsPatch) async {
        defer {
            queuedPatches.removeAll { $0.id == patch.id }
            // Normally unchanged; after a failure this drops the change that did not take.
            pendingSettings = queuedPatches.reduce(settings) { $0.merging($1.edited, since: $1.base) }
        }
        let new = settings.merging(patch.edited, since: patch.base)
        guard new != settings else { return }
        if new.groupCode != settings.groupCode {
            let item = store.groupCodeItem
            let code = new.groupCode
            let failure = await Task.detached { () -> KeychainError? in
                do throws(KeychainError) { try item.write(code); return nil } catch { return error }
            }.value
            if let failure {
                groupCodeSaveError = failure.localizedDescription
                return
            }
            groupCodeSaveError = nil
        }
        #if os(iOS)
        let old = settings.configuration(hostname: hostname, downloadDirectory: downloadDirectory)
        let next = new.configuration(hostname: hostname, downloadDirectory: downloadDirectory)
        let portsChange = old.port != next.port || old.authPort != next.authPort
        // What restarts a running session (`WarpSession.update`) starts it again: behind the gate.
        let restarts = portsChange || old.groupCode != next.groupCode
            || old.allowedNetworkScope != next.allowedNetworkScope
        if portsChange {
            // Withdrawn before the change is applied, so no share sheet binds the two ports being
            // left while the session moves (fail closed: without ports the sheet leaves its files
            // to the app). Published again below, once the session has the new ones.
            sessionPorts = nil
            outbox?.publishIdentity()
        }
        #endif
        store.saveWithoutGroupCode(new)
        settings = new
        #if os(iOS)
        // The sheet sends under this identity; its display name may have changed.
        outbox?.publishIdentity()
        if restarts, !(await yieldToSheet()) {
            // Left the front during the wait: the change goes to a stopped session, which starts
            // at the next foreground. Deferred before the stop, which can take seconds: a return
            // to the front meanwhile then queues the start behind this commit.
            deferStart(.start)
            await session.stop()
        }
        #endif
        await updateSessionConfiguration()
        #if os(iOS)
        if portsChange {
            sessionPorts = AppIdentity.Ports(port: next.port, authPort: next.authPort)
            outbox?.publishIdentity()
        }
        #endif
    }

    #if os(macOS)
    func setDownloadDirectory(_ url: URL) {
        do {
            try downloads.change(to: url)
        } catch {
            report(error, title: "Could Not Use That Folder")
            return
        }
        downloadDirectory = downloads.url
        pushConfiguration()
    }

    func resetDownloadDirectory() {
        downloads.resetToDefault()
        downloadDirectory = downloads.url
        pushConfiguration()
    }

    /// Opens ~/Downloads once at launch, so macOS asks for access to it now rather than when the
    /// first file arrives (creating the folder, at init, does not count as access). The read waits
    /// for the user's answer, so it runs off the main thread. A folder the user picked is granted
    /// through its bookmark and needs no check.
    private func checkDownloadAccess() {
        guard downloads.isDefault else { return }
        let path = downloadDirectory.path
        Task { [weak self] in
            let readable = await Task.detached { (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil }.value
            guard !readable, let self, self.downloads.isDefault else { return }
            self.appendLog("No access to the Downloads folder")
            self.report("\(Platform.appName) can't open your Downloads folder, so received files can't be saved there. "
                        + "Allow it in System Settings › Privacy & Security › Files & Folders, "
                        + "or choose another folder in Settings.",
                        title: "Downloads Folder Not Available")
        }
    }
    #endif

    var isDefaultDownloadDirectory: Bool { downloads.isDefault }

    func dismissGroupCodeSaveError() {
        groupCodeSaveError = nil
    }

    /// Queues a configuration update. The configuration is built when the command runs, not now:
    /// a group-code change queued earlier may still be waiting on the Keychain, and a snapshot
    /// taken now would put the session back on the old code once it lands.
    private func pushConfiguration() {
        enqueue { [weak self] in await self?.updateSessionConfiguration() }
    }

    /// Runs inside the command chain.
    private func updateSessionConfiguration() async {
        guard groupCodeStatus == .ready else { return }
        await session.update(configuration: settings.configuration(hostname: hostname,
                                                                    downloadDirectory: downloadDirectory,
                                                                    autoAcceptDevices: autoAcceptDevices))
    }

    // MARK: Errors

    func report(_ error: any Error, title: String) {
        alert = AppAlert(title: title, message: error.localizedDescription)
    }

    func report(_ message: String, title: String) {
        alert = AppAlert(title: title, message: message)
    }
}
