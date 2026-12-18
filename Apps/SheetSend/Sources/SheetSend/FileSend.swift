// SPDX-License-Identifier: MPL-2.0
//
// Part of Warp Transfer, a third-party, Warpinator-compatible app.
// Not affiliated with Linux Mint or the Warpinator developers.

import Foundation
import os
import OutboxKit
import Synchronization
import WarpCore

/// The share sheet sends a share of files itself (vault 18.10, step 2, flow steps 2-12): a
/// short-lived, send-only `WarpSession` under the app's ConnectID, bound on the app's own two
/// ports on every address, which is the lock between the two processes. It announces nothing,
/// registers directly with the chosen device, offers once and follows the pull.
///
/// Two promises hold whatever happens, and every path below is built around them:
/// - **Never pulled and also queued as new.** The pull starts only through `FileSendGate`, whose
///   `startPull` (the core's `mayStart`) records `reachedTransfer` in job.json before the first
///   byte, and refuses once the share has been settled any other way. Every reason to stop goes
///   through the same gate, so the first outcome stands.
/// - **Never two copies.** Whatever may have reached the receiver leaves the sheet as a job the
///   app sends again only on a tap (`SheetPolicy`), and a job the sheet delivered is recorded in
///   `SentFiles` before it is removed, which settles a job the app took over meanwhile.
///
/// The job is held in sheet/ (write-ahead) as soon as the lease is taken, so from there on the
/// app takes it over if the sheet dies. The share is settled exactly once (`finishNow`),
/// synchronously, before teardown: on the normal path once the gate has its outcome, and on an
/// expiry from the expiry handler's own thread (`expire()`). Teardown cuts the session at the
/// socket (`abortNow`), so the ports are free the moment it returns, releases the lease and posts
/// net.released and the outbox signal.
///
/// Create one per share and call `run` once. The actions (`cancel`, `stop`, `handOff`,
/// `expire`) may come from any thread, before, during or after `run`.
///
/// A text (`OutboxJob.Payload.text`, 2026-12-10) goes the same way when the device refused the
/// sheet's `DirectNote` as a sender it does not know (it restarted since it last saw the phone):
/// probe, lease, bind, register, online, then one SendTextMessage instead of the offer. Its job
/// is never held and never settled here: it stays in staging/ for the sheet's text path, which
/// reads the call's outcome from `textCall` once `run` returns.
public final class FileSend: Sendable {
    // MARK: Types

    public struct Request: Sendable {
        /// The App Group root.
        public var root: URL
        /// The share as the sheet would commit it: its id is the staged job's, and it has a target
        /// and files (held and offered as it is) or a text (sent, never held).
        public var job: OutboxJob
        public var identity: AppIdentity
        public var route: FileRoute
        /// The group code. It may block (the Keychain), so it is called once, off the main thread.
        /// nil when it cannot be read: nothing is sent, and the share goes to the app.
        public var groupCode: @Sendable () -> String?
        /// Asked once, at the settlement, with the reason: true keeps a share that would go to the
        /// app (ready/) for the sheet instead, back in staging/ (`Result.Placement.restaged`), so
        /// that the sheet tries again, or drops it. The default hands it to the app, as before
        /// 2026-12-10.
        public var keepsShare: @Sendable (Reason) -> Bool

        public init(root: URL, job: OutboxJob, identity: AppIdentity, route: FileRoute,
                    groupCode: @escaping @Sendable () -> String?,
                    keepsShare: @escaping @Sendable (Reason) -> Bool = { _ in false }) {
            self.root = root
            self.job = job
            self.identity = identity
            self.route = route
            self.groupCode = groupCode
            self.keepsShare = keepsShare
        }
    }

    /// The limits of `DirectFileLimits`, and what tests change.
    public struct Options: Sendable {
        /// The lease's renewal and the gate's tick.
        public var tick = DirectFileLimits.leaseRenew
        /// A tick, or a pull, later than this after the last tick means the sheet was frozen.
        public var frozenAfter = DirectFileLimits.leaseLive
        public var probe = DirectFileLimits.probe
        public var online = DirectFileLimits.online
        public var quickAccept = DirectFileLimits.quickAccept
        public var stall = DirectFileLimits.stall
        public var finishIfLeft = DirectFileLimits.finishIfLeft
        public var cancelRPC = DirectFileLimits.cancelRPC
        /// How long `run` waits, once the share is settled, for the session's stop to confirm that
        /// both listeners have closed (`drain`).
        public var teardown = DirectFileLimits.teardown
        /// The Darwin notifications. Tests use names of their own: these reach every process.
        public var networkWanted = OutboxSignal.networkWanted
        public var networkReleased = OutboxSignal.networkReleased
        public var outboxChanged = OutboxSignal.name
        /// The session takes nothing in (`acceptsIncoming` off); it still needs a folder.
        public var downloadDirectory = FileManager.default.temporaryDirectory
        /// The addresses the session puts in its certificate and registration. nil, as the app:
        /// this device's own, on the networks `networkScope` allows, which are also where it binds,
        /// as the app's session does: the second bind of the same address fails, which is the lock.
        /// Tests on loopback set 127.0.0.1, and the bind is then on every address.
        public var addressOverride: [IPAddress]?
        /// The networks the session and its probe may use. nil: those the user allowed in the app
        /// (`SheetSettings.outsideNetworks`, the App Group's), as the app's session uses them.
        public var networkScope: NetworkScope?
        /// Tests: awaited at each step, where a test can act (kill the sheet, accept, expire).
        var onStep: (@Sendable (Step) async -> Void)?
        /// Tests: awaited before each event of the session is handled, where a test can hold them.
        var onEvent: (@Sendable (WarpEvent) async -> Void)?

        public init() {}
    }

    /// Where the send has got to, for the screen.
    public enum Update: Sendable, Equatable {
        /// Checking the device, binding, registering, offering.
        case connecting
        /// The offer is out and has not been pulled within `quickAccept`: the receiver asks.
        case awaitingAccept
        case pulling(bytes: UInt64, total: UInt64, bytesPerSecond: Double)
        /// Every piece is written; waiting for the receiver to confirm it has them.
        case finishing
        /// The share is settled (the gate has its outcome): it is being withdrawn, saved or tidied
        /// up, and nothing the user does can change it any more. The last update.
        case settling
    }

    /// Why the sheet gives the share to the app before it has been pulled.
    public enum HandOff: String, Sendable, Equatable {
        /// "Continue in Warp Transfer".
        case continueInApp
        /// The sheet was swiped away.
        case dismissed
        /// NSExtensionHostDidEnterBackground: Home, the lock, an app switch.
        case hostLeft
        /// NSExtensionHostWillResignActive while no expiring activity is held. Without one the sheet
        /// may be suspended at once: use `handOffNow`.
        case resignedActive
        /// The app asked for its ports back (net.wanted).
        case networkWanted
        /// This device's addresses changed (`WarpSession.addressChanges`).
        case addressChanged
    }

    /// Why the share ended the way it did. Logged, and used for the sheet's last sentence where
    /// the outcome alone does not say it.
    public enum Reason: Sendable, Equatable, CustomStringConvertible {
        case delivered
        /// Finished, but the receiver's stack does not confirm what its app has written.
        case unconfirmed
        case declined
        /// Cancel while waiting: dropped.
        case cancelled
        /// Stop during the pull.
        case stopped
        case noGroupCode
        case unreachable(String)
        /// Another sheet holds the lease.
        case busy
        case noPorts
        case leaseFailed(String)
        case holdFailed(String)
        /// The ports are taken (the app holds them), or the session could not start.
        case bindFailed(String)
        case notOnline(String)
        case offerFailed(String)
        case handOff(HandOff)
        case pullFailed(String)
        case stalled
        /// The receiver's StartTransfer was turned down by the gate (settled, frozen, moved).
        case pullRefused
        case expired
        /// A tick came too late: the sheet was frozen.
        case frozen
        /// Another sheet took the lease: this one was frozen past its life.
        case leaseLost
        /// Tests: the sheet stopped without settling, as a killed process does.
        case abandoned

        public var description: String {
            switch self {
            case .delivered: "delivered"
            case .unconfirmed: "finished, not confirmed"
            case .declined: "declined"
            case .cancelled: "cancelled"
            case .stopped: "stopped"
            case .noGroupCode: "no group code"
            case .unreachable(let why): "unreachable: \(why)"
            case .busy: "another sheet holds the lease"
            case .noPorts: "no ports"
            case .leaseFailed(let why): "lease: \(why)"
            case .holdFailed(let why): "hold: \(why)"
            case .bindFailed(let why): "bind: \(why)"
            case .notOnline(let why): "not online: \(why)"
            case .offerFailed(let why): "offer: \(why)"
            case .handOff(let why): "hand-off (\(why.rawValue))"
            case .pullFailed(let why): "pull: \(why)"
            case .stalled: "stalled"
            case .pullRefused: "pull refused"
            case .expired: "expired"
            case .frozen: "frozen"
            case .leaseLost: "lease lost"
            case .abandoned: "abandoned"
            }
        }
    }

    public struct Result: Sendable, Equatable {
        public enum Placement: Sendable, Equatable {
            /// Delivered, declined or cancelled: the job is gone.
            case removed
            /// In ready/, for the app.
            case handedOff
            /// Never held: committed from staging/ to ready/, today's path.
            case committed
            /// Kept for the sheet (`Request.keepsShare`): back in staging/, nothing in the outbox.
            /// The sheet tries again, drops it, or commits it itself.
            case restaged
            /// The app took it over first; its sweep settles it.
            case takenOver
            /// A write failed: the job stays in sheet/ for the app's takeover.
            case leftForTakeover
            /// The staging folder was marked interrupted before it could be held or committed.
            case interrupted
            /// It could be neither held nor committed (the staging folder is not a complete job).
            case failed(String)
            /// Tests: nothing was settled (a simulated kill).
            case abandoned
        }

        public var outcome: FileSendGate.Outcome
        public var placement: Placement
        public var reason: Reason
        /// The job as settled: the shape the app has now, or had before it was removed.
        public var job: OutboxJob
        /// An offer went out, or may have.
        public var offered: Bool
        /// The payload bytes the receiver pulled before the share settled, in offer order (the
        /// last count the core reported, before compression). Bytes handed to gRPC, not yet
        /// known to have arrived: `FileSendEnding.remainingFiles` allows for those in flight.
        public var pulledBytes: UInt64 = 0

        /// The share is the app's to send now: in ready/, or left for its takeover.
        public var isForTheApp: Bool {
            switch placement {
            case .handedOff, .committed, .takenOver, .leftForTakeover: true
            case .removed, .restaged, .interrupted, .failed, .abandoned: false
            }
        }
    }

    /// The checkpoints `Options.onStep` sees, in order.
    public enum Step: String, Sendable, Equatable, CaseIterable {
        case probing, leased, held, bound, online, offering, offered, pulling
        /// A stop of the pull begins (`stopPull`), before its StopTransfer.
        case stopping
        /// That stop's StopTransfer has returned (or there was none to make); it settles next,
        /// as stopped if the user has asked by then.
        case cut
        /// The gate has its outcome; before the offer is withdrawn and the share settled, while
        /// the session still answers.
        case settling
    }

    public enum SetupError: Error, Equatable {
        /// The job has no target, or is neither a share of files nor a text.
        case notAFileShare
        case outbox(String)
    }

    // MARK: State

    private struct Progress {
        var bytes: UInt64 = 0
        var total: UInt64
        var bytesPerSecond: Double = 0
        var allWritten = false
        /// When the bytes last moved, or the pull started.
        var lastChange: ContinuousClock.Instant?
    }

    /// Quick state, under one lock that is never held across I/O.
    private struct Control {
        var running = false
        var onUpdate: (@Sendable (Update) -> Void)?
        var lastUpdate: Update?
        var reason: Reason?
        var offered = false
        var transferID: TransferID?
        var offeredAt: ContinuousClock.Instant?
        var announcedWaiting = false
        var sawPull = false
        var stopping = false
        var progress: Progress
        var status: ServiceStatus?
        var peerState: PeerState?
        var registrationError: String?
        var networkWantedSeen = false
        var leaseStage = SheetLease.Stage.connecting
        /// This device's address on the way to the receiver, once online: the one the pull runs
        /// over. An address change that keeps it cuts nothing (`watch`).
        var boundAddress: IPAddress?
        var tasks: [Task<Void, Never>] = []
        var tasksClosed = false
    }

    /// What the sheet owns: the session, the lease, the held job. Taken, changed and given up
    /// only under this lock, so the settlement sees exactly what was taken. Held across short
    /// file I/O and `abortNow` (at most 500 ms); it may take `control` inside, never the reverse.
    private struct Ownership {
        var finished: Result?
        var session: WarpSession?
        var lease: SheetLease?
        var held = false
        var observer: OutboxSignalObserver?
    }

    private enum Trigger { case normal, expired, frozen, leaseLost }

    static let log = Logger(subsystem: "com.streamx3.warptransfer.ios.share", category: "files")
    private static let signalQueue = DispatchQueue(label: "com.streamx3.warptransfer.share.signals")

    public let request: Request
    public let options: Options
    private let outbox: Outbox
    private let journal: SentFilesJournal
    private let leaseFile: SheetLeaseFile
    private let boot: String?
    private let gate: FileSendGate
    private let peer: ConnectID
    private let files: [OutboxJob.File]
    /// A text share's message; nil for files.
    private let text: String?
    /// A text share's call, as `DirectSend`'s: it starts only through this gate, so an expiry
    /// (`SendGate.expire`) before it means nothing went out, and after it that it may have
    /// arrived. Settled by the time `run` returns. Unused for files.
    public let textCall = SendGate()
    private let started = ContinuousClock.now
    private let control: Mutex<Control>
    private let ownership = Mutex(Ownership())
    private let killed = Atomic(false)

    public init(request: Request, options: Options = Options()) throws(SetupError) {
        guard let target = request.job.target else { throw .notAFileShare }
        switch request.job.payload {
        case .files(let list) where !list.isEmpty:
            files = list
            text = nil
        case .text(let message) where !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            files = []
            text = message
        default:
            throw .notAFileShare
        }
        do {
            outbox = try Outbox(root: request.root)
            journal = try SentFilesJournal(root: request.root)
        } catch {
            throw .outbox(String(describing: error))
        }
        self.request = request
        self.options = options
        leaseFile = SheetLeaseFile(root: request.root)
        boot = currentBootID()
        gate = FileSendGate(outbox: outbox, boot: boot, frozenAfter: options.frozenAfter)
        peer = ConnectID(rawValue: target.peer)
        control = Mutex(Control(progress: Progress(total: request.job.totalBytes)))
    }

    /// The gate's stage: preparing, connecting, offered, pulling, settled.
    public var stage: FileSendGate.Stage { gate.stage }

    // MARK: Run

    /// Flow steps 2-10: probe, lease, hold, bind, register, offer, follow the pull, settle and
    /// tear down. Returns once the share is settled and the session is gone, with how it ended.
    /// `onUpdate` comes from any thread. Call once.
    public func run(onUpdate: @escaping @Sendable (Update) -> Void = { _ in }) async -> Result {
        let first = control.withLock { c -> Bool in
            guard !c.running else { return false }
            c.running = true
            c.onUpdate = onUpdate
            return true
        }
        guard first else {
            _ = await gate.outcome()
            return finishNow(.normal)
        }
        note(text == nil ? "start: \(files.count) item(s), \(request.job.totalBytes) bytes to \(peer.rawValue)"
                         : "start: a text to \(peer.rawValue)")
        observeNetworkWanted()
        let steps = Task.detached { await self.steps() }
        let outcome = await gate.outcome()
        // Nothing on screen can change the share now: no Cancel, Stop or Continue that would do
        // nothing.
        emit(.settling)
        steps.cancel()
        let result = await finalize(outcome)
        // A text's call, unless it has its outcome: settled for the stage it reached (the session
        // is cut now), so a call that started counts as one that may have arrived.
        if text != nil { textCall.expire() }
        await drain()
        return result
    }

    // MARK: Actions

    /// Cancel: before the pull, the share is dropped (`discarded`); once pulling, as `stop()`.
    public func cancel() {
        guard !isPulling else { return stop() }
        note("cancel")
        noteReason(.cancelled)
        if gate.withdraw(.cancel) == nil { stop() }
    }

    /// Stop: the pull is cut and the share kept for a tap ("Stopped"). Before the pull it is kept
    /// for the app to send, as on a hand-off.
    ///
    /// During the pull the user's word is recorded in the gate before this returns
    /// (`FileSendGate.markUserStopped`), so whatever settles the share next keeps it as stopped:
    /// this stop, an automatic one already under way (a stall, a hand-off), a failure, or a
    /// settlement that cannot wait (`handOffNow`, `expire()`, a late tick, a lost lease). A pull
    /// that finished first is kept as it ended. A Stop that comes once the share is settled
    /// changes nothing, by design: the first outcome stands, as everywhere else (a pull that
    /// finished stays sent, one already kept as cut stays so).
    public func stop() {
        switch gate.stage {
        case .settled:
            return
        case .pulling:
            stopPullForUser()
        case .preparing, .connecting, .offered:
            noteReason(.stopped)
            if gate.withdraw(.handOff) == nil { stopPullForUser() }
        }
    }

    /// The user's Stop once pulling: recorded in the gate at once, then the pull is cut off this
    /// thread. Nothing to cut if the share has settled meanwhile.
    private func stopPullForUser() {
        guard gate.markUserStopped() else { return }
        Task.detached { await self.stopPull(byUser: true, reason: .stopped) }
    }

    /// The app should send the share instead. Before the pull it is withdrawn and handed to the
    /// app as new. During the pull: Continue, a swipe-down and net.wanted let it finish; the host
    /// leaving, a resign-active with no activity held and an address change let it finish only if
    /// about `finishIfLeft` or less is left, and otherwise stop it (kept for a tap).
    ///
    /// net.wanted is posted again every second while the app waits: only the first counts, and
    /// its decision sticks.
    public func handOff(_ reason: HandOff) {
        if reason == .networkWanted {
            let first = control.withLock { c -> Bool in
                defer { c.networkWantedSeen = true }
                return !c.networkWantedSeen
            }
            guard first else { return }
        }
        note("hand-off: \(reason.rawValue) at \(gate.stage)")
        if isPulling { return pullingHandOff(reason) }
        if case .settled = gate.stage { return }
        noteReason(.handOff(reason))
        if gate.withdraw(.handOff) == nil { pullingHandOff(reason) }
    }

    /// A hand-off that cannot wait (failure row 17): the host left, or resigned active, while no
    /// expiring activity holds the time, so the sheet may be suspended as soon as this returns.
    /// Synchronously, as on an expiry: the gate settles for the stage reached (before the pull:
    /// new, which the app sends by itself; pulling: reached, kept for a tap, as stopped if the
    /// user has asked), the share is settled where it is, the session is cut at the socket and
    /// the lease released. No offer, pull or port is left to a frozen sheet. Nothing waits for a
    /// CancelTransferOpRequest, so the receiver's row ends "Connection lost" rather than
    /// "cancelled". Returns how the share ended, also if it had ended already. Blocks for file
    /// I/O and at most 500 ms of `abortNow`.
    @discardableResult
    public func handOffNow(_ reason: HandOff) -> Result {
        note("hand-off now: \(reason.rawValue) at \(gate.stage)")
        noteReason(.handOff(reason))
        return finishNow(.normal)
    }

    /// Flow step 11, from the expiring activity's handler, synchronously: the gate settles for
    /// the stage reached (before the pull: new; pulling: reached, stopped if the user has asked)
    /// and no pull can start, the share is settled, the session is cut at the socket, and the
    /// lease released. Returns how the share ended, also if it had ended already. Blocks for file
    /// I/O and at most 500 ms of `abortNow`.
    @discardableResult
    public func expire() -> Result {
        note("expire at \(gate.stage)")
        noteReason(.expired)
        return finishNow(.expired)
    }

    // MARK: Steps

    private func steps() async {
        emit(.connecting)
        await step(.probing)
        guard !isOver else { return }

        // 2. Probe, with no port bound.
        guard let code = request.groupCode() else { return settle(.new, .noGroupCode) }
        guard let ports = request.identity.ports else { return settle(.new, .noPorts) }
        guard !isOver else { return }
        let route = request.route
        let target = DirectNote.Target(address: route.address, port: route.port, authPort: route.authPort,
                                       apiVersion: "2", hostname: route.hostname,
                                       networkScope: networkScope(groupCode: code))
        do throws(DirectNoteError) {
            try await DirectNote.check(as: ConnectID(rawValue: request.identity.connectID),
                                       hostname: request.identity.hostname, to: target, groupCode: code,
                                       timeout: options.probe)
        } catch {
            return settle(.new, .unreachable(error.errorDescription ?? String(describing: error)))
        }
        note("probe: \(route.hostname) answered with our group code")
        guard !isOver else { return }

        // 3. Lease, then hold the job (write-ahead): from here the app takes it over if the sheet
        // dies. Before the bind, not after registering (the design's step 5): staging has ended
        // when the sheet routes, so nothing waits for it, and a sheet killed while binding or
        // registering leaves a job the app sends, rather than a staging folder swept after an hour.
        switch acquireLease() {
        case .acquired: break
        case .over: return
        case .busy: return settle(.new, .busy)
        case .failed(let why): return settle(.new, .leaseFailed(why))
        }
        await step(.leased)
        guard !isOver else { return }
        // A text stays in staging/, for the sheet's text path.
        if text == nil {
            switch hold() {
            case .held: break
            case .over: return
            case .failed(let why): return settle(.new, .holdFailed(why))
            }
            await step(.held)
        }
        guard gate.startConnecting() else { return }
        startTick()

        // Bind the app's ports on every address: the lock.
        guard let session = makeSession(groupCode: code, ports: ports) else { return }
        watch(session)
        await session.start()
        switch await startStatus() {
        case .running?: break
        case let other: return settle(.new, .bindFailed(other.map { String(describing: $0) } ?? "no status"))
        }
        await step(.bound)
        guard !isOver else { return }

        // 4. Register directly with the device, and wait for it to come online.
        let deadline = ContinuousClock.now + options.online
        let address = route.address.contains(":") ? "[\(route.address)]:\(route.authPort)" : "\(route.address):\(route.authPort)"
        let registration = Task.detached { [weak self] in
            do {
                try await session.connect(toAddress: address)
            } catch {
                self?.control.withLock { $0.registrationError = Self.describe(error) }
            }
        }
        defer { registration.cancel() }
        while true {
            if isOver { return }
            let (state, failed) = control.withLock { ($0.peerState, $0.registrationError) }
            if state == .online { break }
            if let failed { return settle(.new, .notOnline(failed)) }
            if ContinuousClock.now >= deadline {
                return settle(.new, .notOnline("not online \(options.online) after registering (\(state.map { "\($0)" } ?? "unknown"))"))
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        note("online")
        let bound = Self.localAddress(toward: route.address, port: route.authPort)
        control.withLock { $0.boundAddress = bound }
        note("bound to \(bound.map { "\($0)" } ?? "an unknown address")")
        await step(.online)
        guard !isOver else { return }
        if let text { return await sendText(text, on: session) }

        // 6. Offer, under a key written down first.
        let key = await session.reserveOfferKey()
        let id = TransferID(peer: peer, key: key)
        control.withLock { $0.transferID = id }
        guard gate.offering(key, job: heldJob) else {
            // Settled meanwhile, or job.json could not be written (then settled as new).
            return noteReason(.holdFailed("the offer could not be recorded"))
        }
        control.withLock { $0.leaseStage = .waiting }
        await step(.offering)
        guard !isOver else { return }
        // Only now may an offer reach the device: an outcome settled before this says nothing
        // was offered.
        control.withLock { c in
            c.offered = true
            c.offeredAt = .now
        }
        let items = outbox.itemsURL(request.job.id, in: .sheet)
        let urls = files.map { items.appending(path: $0.name, directoryHint: .notDirectory) }
        do {
            _ = try await session.send(urls, to: peer,
                                       options: SendOptions(reuseKey: key, compress: request.job.compress),
                                       mayStart: { [weak self] in self?.mayStart() ?? false })
            note("offered under \(key)")
        } catch {
            if isPulling {
                // An auto-accepting receiver pulled before the offer call returned: follow it.
                note("the offer call failed (\(Self.describe(error))), but the receiver is pulling")
            } else {
                noteReason(.offerFailed(Self.describe(error)))
                _ = gate.withdraw(.handOff)
            }
        }
        await step(.offered)
        // 7, 8: the events, the monitor, the actions and the tick decide from here.
    }

    /// A text share's call, once the device holds this session online (it knows the sender now).
    /// Steps `.offering` before the call and `.offered` after it. The call starts only through
    /// `textCall`; the gate here settles once it has returned (`sent` from connecting reads as
    /// `reached`, which a text never uses: its outcome is `textCall`'s).
    private func sendText(_ text: String, on session: WarpSession) async {
        control.withLock { $0.leaseStage = .waiting }
        await step(.offering)
        guard !isOver else { return }
        // Settled meanwhile (an expiry): no call.
        guard textCall.startDialing(), textCall.startCall() else { return settle(.new, .expired) }
        control.withLock { $0.offered = true }
        do {
            try await session.sendText(text, to: peer)
            textCall.settle(.sent)
            note("text sent")
            settle(.sent, .delivered)
        } catch {
            let why = Self.describe(error)
            // The session's own checks come before the call; anything else may have arrived.
            let beforeTheCall = switch error as? WarpError {
            case .notRunning?, .unknownPeer?, .peerNotOnline?, .nothingToSend?: true
            default: false
            }
            textCall.settle(.queue(reason: why, mayHaveArrived: !beforeTheCall))
            note("text not sent (\(why)); may have arrived: \(!beforeTheCall)")
            settle(.new, .offerFailed(why))
        }
        await step(.offered)
    }

    /// The core's `mayStart`, on the session's actor when the receiver calls StartTransfer.
    private func mayStart() -> Bool {
        guard !killed.load(ordering: .acquiring) else { return false }
        guard gate.startPull() else {
            noteReason(.pullRefused)
            note("pull refused at \(gate.stage)")
            return false
        }
        control.withLock { c in
            c.progress.lastChange = .now
            c.leaseStage = .pulling
        }
        note("pulling")
        return true
    }

    /// Flow step 9's start: withdraws an offer that may still be out, then settles and tears down.
    private func finalize(_ outcome: FileSendGate.Outcome) async -> Result {
        if let done = finishedResult() { return done }
        control.withLock { $0.leaseStage = .settling }
        // While the session still answers: a StartTransfer that comes now is refused by the gate.
        await step(.settling)
        if let done = finishedResult() { return done }
        let id = control.withLock { $0.transferID }
        if outcome == .new || outcome == .discarded, let id, let session = currentSession() {
            // The receiver's row then says cancelled by the sender, instead of waiting until the
            // session ends. Bounded: an unanswered call costs `cancelRPC`. Nothing to tell for an
            // offer that never went out: the session answers at once for an id it does not know.
            let state = await session.cancel(id, rpcTimeout: options.cancelRPC)
            note("offer withdrawn: \(state.map { "\($0)" } ?? "no record")")
        }
        return finishNow(.normal)
    }

    /// Once the share is settled and the session cut (`abortNow`), waits at most `teardown` for
    /// the session's own stop, which returns once both servers have finished. `abortNow` waits
    /// at most 500 ms for the sockets to close; an event loop busy for longer would leave a
    /// listener open after it returns, and the sheet must not hold the app's ports when it calls
    /// `completeRequest`, which follows `run`.
    private func drain() async {
        guard let session = currentSession() else { return }
        let started = ContinuousClock.now
        if await Self.waitAtMost(options.teardown, { await session.stop() }) {
            note("session stopped \(ContinuousClock.now - started) after the settlement")
        } else {
            note("session not stopped within \(options.teardown)")
        }
    }

    /// Runs `work` and waits for it at most `limit`; true if it finished in time.
    private static func waitAtMost(_ limit: Duration, _ work: @escaping @Sendable () async -> Void) async -> Bool {
        let pending = Pending()
        return await withCheckedContinuation { continuation in
            pending.set(continuation)
            let timer = Task {
                try? await Task.sleep(for: limit)
                pending.resume(false)
            }
            Task {
                await work()
                timer.cancel()
                pending.resume(true)
            }
        }
    }

    /// A continuation resumed once, by whichever comes first.
    private final class Pending: Sendable {
        private let continuation = Mutex<CheckedContinuation<Bool, Never>?>(nil)
        func set(_ new: CheckedContinuation<Bool, Never>) { continuation.withLock { $0 = new } }
        func resume(_ value: Bool) {
            let taken = continuation.withLock { c -> CheckedContinuation<Bool, Never>? in
                defer { c = nil }
                return c
            }
            taken?.resume(returning: value)
        }
    }

    // MARK: Settlement and teardown

    /// Settles the share once, synchronously, then tears down: the gate's standing outcome (or
    /// the stage's, on an expiry) decides; the job is settled where it is; the session is cut at
    /// the socket; the lease is released; net.released and the outbox signal are posted. A second
    /// call returns the first's result.
    @discardableResult
    private func finishNow(_ trigger: Trigger) -> Result {
        var leaseReleased = false
        var newlyFinished = false
        let result = ownership.withLock { own -> Result in
            if let done = own.finished { return done }
            newlyFinished = true
            let outcome = gate.expire()
            switch trigger {
            case .normal: break
            case .expired: noteReason(.expired)
            case .frozen: noteReason(.frozen)
            case .leaseLost: noteReason(.leaseLost)
            }
            let reason = finalReason(for: outcome)
            let (placement, job) = settleJob(outcome, held: own.held, reason: reason)
            // Teardown, in this order: the ports are free before the app can see the lease go.
            own.session?.abortNow()
            if let lease = own.lease {
                do {
                    if try !leaseFile.release(lease) { note("lease: no longer ours to release") }
                } catch {
                    note("lease release: \(error)")
                }
                leaseReleased = true
            }
            own.observer?.cancel()
            own.observer = nil
            let (offered, pulled) = control.withLock { ($0.offered, $0.progress.bytes) }
            let result = Result(outcome: outcome, placement: placement, reason: reason,
                                job: job, offered: offered, pulledBytes: pulled)
            own.finished = result
            return result
        }
        guard newlyFinished else { return result }
        closeTasks()
        if leaseReleased { OutboxSignal.post(name: options.networkReleased) }
        OutboxSignal.post(name: options.outboxChanged)
        note("settled: \(result.outcome), \(result.placement), \(result.reason)")
        return result
    }

    /// Flow step 9: the job where it is. Never held (still in staging/): committed for the app,
    /// or removed if cancelled. Held: `SheetPolicy`'s settlement through `settleSheetJob`, which
    /// never hands the app a job it might send twice.
    private func settleJob(_ outcome: FileSendGate.Outcome, held: Bool,
                           reason: Reason) -> (Result.Placement, OutboxJob) {
        let id = request.job.id
        // A text is never held, and its staged job is the sheet's text path's to settle.
        if text != nil { return (.restaged, heldJob) }
        guard held else {
            if outcome == .discarded {
                _ = try? outbox.remove(id, from: .staging)
                return (.removed, heldJob)
            }
            if request.keepsShare(reason) {
                // Still in staging/: nothing to move. job.json as held, for the sheet's next step.
                try? outbox.writeJob(heldJob, in: .staging)
                return (.restaged, heldJob)
            }
            // Only new can come before the hold; anything else is kept the same way, as new.
            do {
                try? outbox.writeJob(heldJob, in: .staging)
                try outbox.commit(id)
                return (.committed, heldJob)
            } catch OutboxError.interrupted {
                return (.interrupted, heldJob)
            } catch {
                return (.failed(String(describing: error)), heldJob)
            }
        }
        let settlement = SheetPolicy.settlement(of: gate.job ?? heldJob, after: outcome)
        if case .handOff(let kept) = settlement, request.keepsShare(reason) {
            // Back to staging/, never to ready/: the sheet tries again or drops it. job.json as
            // `SheetPolicy` settles it first, so that a job the app takes over meanwhile (the sheet
            // died here) is in the shape a hand-off would have left: one that may have arrived
            // is never sent again without a tap.
            do {
                try outbox.writeJob(kept, in: .sheet)
            } catch OutboxError.movedAway {
                return (.takenOver, kept)
            } catch {
                return (.leftForTakeover, kept)
            }
            do {
                return try outbox.unhold(id) ? (.restaged, kept) : (.takenOver, kept)
            } catch {
                return (.leftForTakeover, kept)
            }
        }
        let job: OutboxJob = switch settlement {
        case .sent(let job), .declined(let job), .discard(let job), .handOff(let job): job
        }
        let placement: Result.Placement = switch outbox.settleSheetJob(settlement, sentFiles: journal) {
        case .removed: .removed
        case .handedOff: .handedOff
        case .takenOver: .takenOver
        case .leftForTakeover: .leftForTakeover
        }
        return (placement, job)
    }

    /// The job as held: new, with no offer.
    private var heldJob: OutboxJob {
        var job = request.job
        job.lastKnownState = .new
        job.offer = nil
        job.lastError = nil
        job.reachedTransfer = false
        return job
    }

    private func finalReason(for outcome: FileSendGate.Outcome) -> Reason {
        if let reason = control.withLock({ $0.reason }) {
            // A reason noted by a path that lost the gate's race says nothing about this outcome.
            switch (outcome, reason) {
            case (.sent, .delivered), (.declined, .declined), (.discarded, .cancelled): return reason
            case (.sent, _): return .delivered
            case (.declined, _): return .declined
            case (.discarded, _): return .cancelled
            // The user's Stop, kept over a stall, hand-off, failure or late tick noted first.
            case (.reached(_, stopped: true), _): return .stopped
            default: return reason
            }
        }
        switch outcome {
        case .sent: return .delivered
        case .declined: return .declined
        case .discarded: return .cancelled
        case .new: return .expired
        case .reached(_, let stopped): return stopped ? .stopped : .pullFailed("ended")
        }
    }

    private func finishedResult() -> Result? {
        ownership.withLock { $0.finished }
    }

    // MARK: Ownership

    private enum Acquisition { case acquired, busy, failed(String), over }

    private func acquireLease() -> Acquisition {
        ownership.withLock { own in
            guard own.finished == nil else { return .over }
            let lease = SheetLease(job: request.job.id, stage: .connecting, bytes: 0, total: request.job.totalBytes,
                                   renewedAt: .now, boot: boot ?? "")
            do {
                switch try leaseFile.acquire(lease) {
                case .acquired:
                    own.lease = lease
                    return .acquired
                case .busy:
                    return .busy
                }
            } catch {
                return .failed(String(describing: error))
            }
        }
    }

    private enum Holding { case held, failed(String), over }

    /// staging/<job> to sheet/<job>, with job.json new. Races the staging activity's
    /// `markInterrupted` exactly as a commit does.
    private func hold() -> Holding {
        ownership.withLock { own in
            guard own.finished == nil else { return .over }
            do {
                try outbox.writeJob(heldJob, in: .staging)
                try outbox.hold(request.job.id)
                own.held = true
                return .held
            } catch {
                return .failed(String(describing: error))
            }
        }
    }

    /// `options.networkScope`, or the one the user allowed in the app.
    private func networkScope(groupCode: String) -> NetworkScope {
        if let scope = options.networkScope { return scope }
        let allowed = SheetSettings.outsideNetworks(usesDefaultGroupCode: GroupKey(code: groupCode).isInsecureDefault)
        return NetworkScope(allowsVPN: allowed.vpn, allowsCarrier: allowed.carrier)
    }

    private func makeSession(groupCode: String, ports: AppIdentity.Ports) -> WarpSession? {
        ownership.withLock { own in
            guard own.finished == nil else { return nil }
            let identity = request.identity
            // Never `bindAddress`: the app's session binds the same addresses (those of
            // `networkScope`), and the second bind of one fails, which is the lock.
            var configuration = WarpConfiguration(
                groupCode: groupCode, displayName: identity.displayName, hostname: identity.hostname,
                port: ports.port, authPort: ports.authPort, downloadDirectory: options.downloadDirectory,
                autoAccept: false, useDiscovery: false, addressOverride: options.addressOverride,
                acceptsIncoming: false, restartsOnNetworkChange: false,
                networkScope: networkScope(groupCode: groupCode))
            // The sheet's sends add to the app's link history (`LinkHistory`), in the App Group.
            configuration.linkHistory = request.root.appending(path: LinkHistory.fileName)
            let session = WarpSession(configuration: configuration,
                                      store: EphemeralStateStore(id: ConnectID(rawValue: identity.connectID)))
            own.session = session
            return session
        }
    }

    private func currentSession() -> WarpSession? {
        ownership.withLock { $0.session }
    }

    /// Renews the lease with the stage and progress. False once it is not ours any more.
    private func renewLease() -> Bool {
        ownership.withLock { own in
            guard own.finished == nil, let lease = own.lease else { return true }
            let (stage, progress) = control.withLock { ($0.leaseStage, $0.progress) }
            let renewed = SheetLease(job: lease.job, stage: stage, bytes: progress.bytes,
                                     total: max(progress.total, lease.total), renewedAt: .now,
                                     boot: lease.boot, pid: lease.pid)
            do {
                guard try leaseFile.renew(renewed) else { return false }
                own.lease = renewed
            } catch {
                // Not renewed this time: if it stays so, the app takes the job over after 30 s,
                // and the gate's writes then fail, which is safe.
                note("lease renew: \(error)")
            }
            return true
        }
    }

    // MARK: Watching

    private func watch(_ session: WarpSession) {
        let events = Task.detached { [weak self] in
            for await event in session.events {
                guard let self, !Task.isCancelled else { return }
                await self.handle(event)
            }
        }
        let addresses = Task.detached { [weak self] in
            for await change in session.addressChanges {
                guard let self, !Task.isCancelled else { return }
                self.note("addresses changed: \(change.joined(separator: ", "))")
                // Only the address the session talks to the receiver on matters: cellular and
                // IPv6 temporary addresses come and go without touching it (2026-12-11).
                if let mine = self.control.withLock({ $0.boundAddress }),
                   change.contains(where: { IPAddress($0) == mine }) {
                    self.note("ours (\(mine)) is still there: nothing to do")
                    continue
                }
                self.handOff(.addressChanged)
            }
        }
        let monitor = Task.detached { [weak self] in
            while let self, !self.isOver, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                await self.monitorOnce()
            }
        }
        addTasks([events, addresses, monitor])
    }

    private func handle(_ event: WarpEvent) async {
        if let hook = options.onEvent { await hook(event) }
        switch event {
        case .status(let status):
            if status != .starting { control.withLock { $0.status = status } }
        case .peer(let snapshot) where snapshot.id == peer:
            control.withLock { $0.peerState = snapshot.state }
        case .transfer(let snapshot) where snapshot.direction == .outgoing:
            guard snapshot.id == control.withLock({ $0.transferID }) else { return }
            if observe(snapshot) { await step(.pulling) }
        case .log(let line):
            Self.log.debug("core: \(line, privacy: .public)")
        default:
            break
        }
    }

    /// One snapshot of the offer: progress, and an outcome once it has ended. True for the first
    /// snapshot of the pull.
    @discardableResult
    private func observe(_ t: TransferSnapshot) -> Bool {
        let now = ContinuousClock.now
        let (update, firstPull) = control.withLock { c -> (Update?, Bool) in
            if t.totalBytes > 0 { c.progress.total = t.totalBytes }
            if t.bytesTransferred != c.progress.bytes {
                c.progress.bytes = t.bytesTransferred
                c.progress.lastChange = now
            }
            c.progress.bytesPerSecond = t.bytesPerSecond
            if t.allWritten { c.progress.allWritten = true }
            guard t.state == .transferring else { return (nil, false) }
            let first = !c.sawPull
            c.sawPull = true
            let p = c.progress
            let update: Update = p.allWritten || (p.total > 0 && p.bytes >= p.total)
                ? .finishing : .pulling(bytes: p.bytes, total: p.total, bytesPerSecond: p.bytesPerSecond)
            return (update, first)
        }
        if t.allWritten { gate.markAllWritten() }
        if let update { emit(update) }
        switch t.state {
        case .finished, .finishedWithWarning:
            if t.state == .finished, t.deliveryConfirmed {
                settle(.sent, .delivered)
            } else {
                settle(.reached(allWritten: t.allWritten, stopped: false), .unconfirmed)
            }
        case .cancelledByReceiver:
            settle(.declined, .declined)
        case .stoppedByReceiver:
            settle(.new, isPulling ? .pullFailed(Self.receiverStopped) : .offerFailed(Self.receiverStopped))
        case .failed(let why):
            settle(.new, isPulling ? .pullFailed(why) : .offerFailed(why))
        case .calculating, .waitingForPermission, .transferring, .cancelledBySender, .stoppedBySender:
            // Ours (a withdrawal, a refused pull, a stop) is settled by whoever made it.
            break
        }
        return firstPull
    }

    /// Every 100 ms: the waiting screen once the receiver has not pulled within `quickAccept`,
    /// and a pull with no progress for `stall`.
    private func monitorOnce() async {
        let now = ContinuousClock.now
        switch gate.stage {
        case .offered:
            let announce = control.withLock { c -> Bool in
                guard !c.announcedWaiting, let at = c.offeredAt, now - at >= options.quickAccept else { return false }
                c.announcedWaiting = true
                return true
            }
            if announce { emit(.awaitingAccept) }
        case .pulling:
            let stalled = control.withLock { c -> Bool in
                guard !c.stopping, !c.progress.allWritten, let last = c.progress.lastChange else { return false }
                return now - last >= options.stall
            }
            if stalled {
                note("no progress for \(options.stall): stopping")
                await stopPull(byUser: false, reason: .stalled)
            }
        default:
            break
        }
    }

    /// Flow step 12: renews the lease, and expires the share if a tick came too late.
    private func startTick() {
        let task = Task.detached { [weak self] in
            while let self, !self.isOver, !Task.isCancelled {
                try? await Task.sleep(for: self.options.tick)
                guard !Task.isCancelled, !self.isOver else { return }
                self.tickOnce()
            }
        }
        addTasks([task])
    }

    private func tickOnce() {
        if gate.tick() != nil {
            note("tick: frozen for more than \(options.frozenAfter)")
            noteReason(.frozen)
            finishNow(.frozen)
            return
        }
        guard renewLease() else {
            note("tick: the lease is not ours any more")
            noteReason(.leaseLost)
            finishNow(.leaseLost)
            return
        }
    }

    /// net.wanted from the app (`handOff(.networkWanted)`).
    private func observeNetworkWanted() {
        do {
            let observer = try OutboxSignalObserver(name: options.networkWanted, queue: Self.signalQueue) { [weak self] in
                self?.handOff(.networkWanted)
            }
            let kept = ownership.withLock { own -> Bool in
                guard own.finished == nil else { return false }
                own.observer = observer
                return true
            }
            if !kept { observer.cancel() }
        } catch {
            note("net.wanted not observed: \(error.description)")
        }
    }

    // MARK: During the pull

    private func pullingHandOff(_ reason: HandOff) {
        switch reason {
        case .continueInApp, .dismissed, .networkWanted:
            note("pulling: finishing (\(reason.rawValue))")
        case .hostLeft, .resignedActive, .addressChanged:
            if let left = timeLeft(), left > options.finishIfLeft {
                note("pulling: about \(left) left, stopping (\(reason.rawValue))")
                Task.detached { await self.stopPull(byUser: false, reason: .handOff(reason)) }
            } else {
                note("pulling: finishing, about \(timeLeft().map { "\($0)" } ?? "nothing") left (\(reason.rawValue))")
            }
        }
    }

    /// What the pull should still take at the rate seen so far (`DirectFileLimits.rate` before
    /// there is one); zero once every piece is written.
    private func timeLeft() -> Duration? {
        let p = control.withLock { $0.progress }
        if p.allWritten { return .zero }
        let left = p.total > p.bytes ? p.total - p.bytes : 0
        let rate = p.bytesPerSecond > 1 ? p.bytesPerSecond : Double(DirectFileLimits.rate)
        return .milliseconds(Int64(min(Double(left) / rate, 86_400) * 1000))
    }

    /// Cuts the pull (StopTransfer, at most `cancelRPC`), then settles: reached, stopped if the
    /// user asked. A pull that ended first is settled as it ended.
    private func stopPull(byUser: Bool, reason: Reason) async {
        // A user's stop that comes while another stop runs is not lost: the gate keeps it as
        // stopped. (`stopPullForUser` has recorded it already; this only backs that up.)
        if byUser { gate.markUserStopped() }
        let (go, id) = control.withLock { c -> (Bool, TransferID?) in
            guard !c.stopping else { return (false, nil) }
            c.stopping = true
            return (true, c.transferID)
        }
        guard go else {
            if byUser { note("stop: a stop is under way; kept as the user's") }
            return
        }
        noteReason(reason)
        await step(.stopping)
        if let id, let session = currentSession() {
            let state = await session.cancel(id, rpcTimeout: options.cancelRPC)
            note("pull stopped: \(state.map { "\($0)" } ?? "no record")")
            // The record as it ended: its last snapshots may not have been handled yet. Every
            // piece handed to gRPC before the cut makes it "Not confirmed; it may have arrived."
            // rather than "Not sent completely.", and a pull that finished first is settled so.
            if let snapshot = await session.transfers().first(where: { $0.id == id }) {
                control.withLock { $0.progress.bytes = max($0.progress.bytes, snapshot.bytesTransferred) }
                if snapshot.allWritten { gate.markAllWritten() }
                if state == .finished { observe(snapshot) }
            }
        }
        await step(.cut)
        // Reached; stopped if the user has asked by now, which the gate decides under its lock.
        gate.settle(.new)
    }

    // MARK: Details

    private var isOver: Bool {
        if killed.load(ordering: .acquiring) { return true }
        if case .settled = gate.stage { return true }
        return false
    }

    private var isPulling: Bool {
        if case .pulling = gate.stage { true } else { false }
    }

    private func settle(_ outcome: FileSendGate.Outcome, _ reason: Reason) {
        noteReason(reason)
        gate.settle(outcome)
    }

    /// The first reason stands, as the gate's first outcome does.
    private func noteReason(_ reason: Reason) {
        control.withLock { c in
            if c.reason == nil { c.reason = reason }
        }
    }

    /// The status `start()` ended in, from the events (the session publishes it only there).
    private func startStatus() async -> ServiceStatus? {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let status = control.withLock({ $0.status }) { return status }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private func emit(_ update: Update) {
        let handler = control.withLock { c -> (@Sendable (Update) -> Void)? in
            guard c.lastUpdate != update, c.lastUpdate != .settling else { return nil }
            c.lastUpdate = update
            return c.onUpdate
        }
        handler?(update)
    }

    private func addTasks(_ tasks: [Task<Void, Never>]) {
        let closed = control.withLock { c -> Bool in
            if !c.tasksClosed { c.tasks += tasks }
            return c.tasksClosed
        }
        if closed { tasks.forEach { $0.cancel() } }
    }

    private func closeTasks() {
        let tasks = control.withLock { c -> [Task<Void, Never>] in
            c.tasksClosed = true
            defer { c.tasks = [] }
            return c.tasks
        }
        tasks.forEach { $0.cancel() }
    }

    private func step(_ step: Step) async {
        note("step \(step.rawValue)")
        if let hook = options.onStep { await hook(step) }
    }

    private func note(_ line: String) {
        let elapsed = ContinuousClock.now - started
        let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        Self.log.notice("+\(ms, privacy: .public) ms \(self.request.job.id.uuidString.prefix(8), privacy: .public): \(line, privacy: .public)")
    }

    static func describe(_ error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
    }

    /// `Reason.pullFailed`'s text when the receiver stopped the pull: never resent by itself.
    static let receiverStopped = "stopped by the receiver"

    /// The local address the system would use to reach `address`: a UDP socket's connect sends
    /// nothing, and `getsockname` then names the source address of the route. nil if there is
    /// no route (no network) or `address` is not an IP address.
    static func localAddress(toward address: String, port: UInt16) -> IPAddress? {
        let host = address.hasPrefix("[") && address.hasSuffix("]") ? String(address.dropFirst().dropLast()) : address
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_socktype = SOCK_DGRAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else { return nil }
        defer { freeaddrinfo(info) }
        let fd = socket(first.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard connect(fd, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0 else { return nil }
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { return nil }
        let family = Int32(storage.ss_family)
        return withUnsafePointer(to: &storage) { pointer -> IPAddress? in
            switch family {
            case AF_INET:
                return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    withUnsafeBytes(of: sin.pointee.sin_addr) { IPAddress(bytes: Array($0)) }
                }
            case AF_INET6:
                return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    withUnsafeBytes(of: sin6.pointee.sin6_addr) { IPAddress(bytes: Array($0)) }
                }
            default:
                return nil
            }
        }
    }

    // MARK: Tests

    /// Tests: the sheet dies here, as a killed process does. Its sockets close (the kernel's part
    /// of a kill), and from now on it writes nothing, renews nothing and settles nothing. `run`
    /// returns at once with `placement` abandoned.
    func killForTest() {
        killed.store(true, ordering: .releasing)
        let session = ownership.withLock { own -> WarpSession? in
            if own.finished == nil {
                own.finished = Result(outcome: .new, placement: .abandoned, reason: .abandoned, job: request.job,
                                      offered: control.withLock { $0.offered })
            }
            own.observer?.cancel()
            own.observer = nil
            return own.session
        }
        session?.abortNow()
        closeTasks()
        // Wakes `run`. In memory only: the gate writes nothing on an expiry.
        _ = gate.expire()
        note("killed")
    }

    /// Tests: the sheet's session, to fake a network change on it.
    var sessionForTest: WarpSession? { currentSession() }

    /// Tests: the share is settled and torn down (or the sheet was killed).
    var isFinishedForTest: Bool { finishedResult() != nil }
}
