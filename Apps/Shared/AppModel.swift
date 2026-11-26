// SPDX-License-Identifier: MPL-2.0

import Foundation
import Observation
import WarpCore
#if os(iOS)
import UIKit
#endif

/// A message for the user, shown as an alert.
struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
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
    private(set) var logLines: [String] = []
    private(set) var settings: AppSettings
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
    @ObservationIgnored private var isSuspended = false
    #if os(iOS)
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    private static let maxLogLines = 500

    init(defaults: UserDefaults = .standard) {
        let store = SettingsStore(defaults: defaults)
        let downloads = DownloadLocation(defaults: defaults)
        // The session is created with the default code but not started until `start()` has read
        // the real one; see `loadGroupCode()`.
        let settings = store.loadWithoutGroupCode()
        let hostname = DeviceHostName.current()
        self.store = store
        self.downloads = downloads
        self.settings = settings
        pendingSettings = settings
        self.hostname = hostname
        downloadDirectory = downloads.url
        session = WarpSession(configuration: settings.configuration(hostname: hostname,
                                                                    downloadDirectory: downloads.url),
                              store: DefaultsStateStore(defaults: defaults))
        OutgoingFiles.removeLeftovers()
    }

    // MARK: Lifecycle

    /// Starts consuming events, reads the group code and then starts the session. Idempotent.
    func start() {
        guard !isStarted else { return }
        isStarted = true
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
    }

    private func loadGroupCodeAndStart() {
        groupCodeStatus = .loading
        let session = session
        enqueue { [weak self] in
            guard let self, let configuration = await self.loadGroupCode() else { return }
            await session.update(configuration: configuration)
            await session.start()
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
            return settings.configuration(hostname: hostname, downloadDirectory: downloadDirectory)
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
        enqueue {
            await session.stop()
            await session.start()
        }
    }

    /// iOS: the app went to the background. Withdraw from the network, keep transfer records.
    func enterBackground() {
        guard isStarted, !isSuspended else { return }
        isSuspended = true
        #if os(iOS)
        // Give the session time to send its goodbyes before iOS freezes the process.
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Suspend network") { [weak self] in
                self?.endBackgroundTask()
            }
        }
        #endif
        let session = session
        enqueue { await session.suspend() }
        #if os(iOS)
        enqueue { [weak self] in await self?.endBackgroundTask() }
        #endif
    }

    /// iOS: back in the foreground after `enterBackground()`.
    func enterForeground() {
        guard isStarted, isSuspended else { return }
        isSuspended = false
        let session = session
        enqueue { await session.resume() }
    }

    #if os(iOS)
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif

    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = commandChain
        commandChain = Task {
            await previous?.value
            await work()
        }
    }

    // MARK: Events

    private func handle(_ event: WarpEvent) {
        switch event {
        case .status(let newStatus):
            status = newStatus
            if case .running = newStatus {
                if runningSince == nil { runningSince = .now }
            } else {
                runningSince = nil
            }

        case .peer(let peer):
            peers[peer.id] = peer
            if peer.state.isStruggling {
                if strugglingSince[peer.id] == nil { strugglingSince[peer.id] = .now }
            } else {
                strugglingSince[peer.id] = nil
            }

        case .peerRemoved(let id):
            peers[id] = nil
            strugglingSince[id] = nil
            unread[id] = nil

        case .transfer(let transfer):
            transfers[transfer.id] = transfer
            if transfer.direction == .outgoing, OutgoingFiles.isDone(transfer.state) {
                outgoing.release(transfer.id)
            }

        case .transferRemoved(let id):
            transfers[id] = nil
            outgoing.release(id)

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
        notes.append(note)
        if note.direction == .incoming, note.peer != selectedPeer {
            unread[note.peer, default: 0] += 1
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

    var pendingOfferCount: Int { transfers.values.count(where: \.isIncomingOffer) }

    var onlineCount: Int { peers.values.count { $0.state == .online } }

    /// The default code is in use, as opposed to merely not having been read yet.
    var showsDefaultCodeWarning: Bool { groupCodeStatus == .ready && settings.usesDefaultGroupCode }

    var hasFinishedTransfers: Bool { transfers.values.contains { !$0.state.isActive } }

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
        if let peer { unread[peer] = nil }
    }

    /// Offers files to a peer. See `OutgoingFiles` for how their security scope is kept open.
    func send(_ urls: [URL], to peer: ConnectID, temporaryItems: [URL] = []) {
        guard !urls.isEmpty else { return }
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
        if !echoed { notes.append(NoteItem(sent: text, to: peer)) }
        return true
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
        let session = session
        Task { await session.remove(id) }
    }

    func clearFinished() {
        for (id, transfer) in transfers where !transfer.state.isActive {
            transfers[id] = nil
            outgoing.release(id)
        }
        let session = session
        Task { await session.clearFinished() }
    }

    /// Throws so the manual-connect sheet can show the error in place.
    func connect(toAddress address: String) async throws {
        try await session.connect(toAddress: address)
    }

    func reconnect(_ peer: ConnectID) {
        let session = session
        Task { await session.reconnect(peer) }
    }

    func clearNotes(with peer: ConnectID) {
        notes.removeAll { $0.peer == peer }
        unread[peer] = nil
    }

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
        store.saveWithoutGroupCode(new)
        settings = new
        await updateSessionConfiguration()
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
                                                                    downloadDirectory: downloadDirectory))
    }

    // MARK: Errors

    func report(_ error: any Error, title: String) {
        alert = AppAlert(title: title, message: error.localizedDescription)
    }

    func report(_ message: String, title: String) {
        alert = AppAlert(title: title, message: message)
    }
}
