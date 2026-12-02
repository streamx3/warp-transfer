// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization
import Testing
@testable import OutboxKit
@testable import SheetSend
@testable import WarpCore

extension SheetSendSuites.FileSendTests {
    // MARK: A hand-off that cannot wait

    enum NowStage: String, CaseIterable, Sendable { case waiting, pulling }

    /// No expiring activity holds the time and the host leaves or resigns active (failure row 17):
    /// `handOffNow` settles by stage and frees the ports before it returns, with no
    /// CancelTransferOpRequest to wait for and no pull left to finish "under the activity".
    @Test(arguments: NowStage.allCases)
    func aHandOffThatCannotWaitSettlesBeforeItReturns(_ stage: NowStage) async throws {
        try await withFixture(autoAccept: stage == .pulling) { f in
            let latch = Latch()
            if stage == .pulling { await f.receiver.setAfterPieceForSheetTest { await latch.wait() } }
            let job = try f.stage(stage == .pulling ? [("clip.mov", 40_000_000)] : [("photo.bin", 300_000)])
            let updates = Updates()
            let send = try f.makeSend(job)
            let running = Task { await send.run { updates.add($0) } }
            if stage == .pulling {
                try await until("pulling") { updates.sawPull }
            } else {
                try await until("waiting for Accept") { updates.sawWaiting }
            }

            let started = ContinuousClock.now
            let now = send.handOffNow(stage == .pulling ? .hostLeft : .resignedActive)
            // Before anything else can run: the process may be suspended right here.
            let portsFree = TestPorts.canBind(f.port) && TestPorts.canBind(f.port + 1)
            let lease = f.leaseFile.read()
            #expect(ContinuousClock.now - started < .seconds(1))
            #expect(portsFree)
            #expect(lease?.stage == .released)
            if stage == .pulling {
                #expect(now.outcome == .reached(allWritten: false, stopped: false))
                #expect(now.reason == .handOff(.hostLeft))
                let ready = try f.outbox.readJob(job.id, in: .ready)
                #expect(ready.reachedTransfer)
                #expect(ready.lastKnownState == .failed)
            } else {
                #expect(now.outcome == .new)
                #expect(now.reason == .handOff(.resignedActive))
                try expectHandedOffAsNew(f, job)
            }
            #expect(now.placement == .handedOff)
            #expect(await running.value == now)
            latch.open()
            expectLetGo(f)
            if stage == .pulling {
                // The pull was cut. The receiver hides a file in progress, so its folder says
                // nothing until it has let go of the pull.
                try await until("the receiver let go") { await f.incoming().first?.state.isActive == false }
                let row = try #require(await f.incoming().first)
                #expect(row.bytesTransferred < job.totalBytes, "the pull went on: \(row.state)")
            }
            #expect(f.received().isEmpty)
        }
    }

    // MARK: An Accept that races the withdrawal

    /// The device's Accept reaches the sheet after Cancel or a hand-off has settled the share, while
    /// its session still answers (failure row 12): the gate refuses the pull with no byte sent, the
    /// laptop's row fails "offer withdrawn", and the share is dropped or goes to the app as new.
    @Test(arguments: [true, false])
    func anAcceptAfterTheWithdrawalIsRefused(cancel: Bool) async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let raced = Counter()
            let send = try f.makeSend(job) { options in
                options.onStep = { step in
                    // The gate has its outcome; the offer is not withdrawn yet.
                    guard step == .settling, let row = await f.waitingRows().first else { return }
                    raced.add()
                    await f.receiver.accept(row.id)
                    try? await until("the pull refused", timeout: 5) {
                        if case .failed = await f.incoming().first(where: { $0.id == row.id })?.state { true } else { false }
                    }
                }
            }
            let running = Task { await send.run { updates.add($0) } }
            try await until("waiting for Accept") { updates.sawWaiting }
            if cancel { send.cancel() } else { send.handOff(.continueInApp) }

            let result = await running.value
            #expect(raced.value == 1, "the Accept did not race the withdrawal")
            if cancel {
                #expect(result.outcome == .discarded)
                #expect(result.placement == .removed)
                #expect(f.outbox.place(of: job.id) == nil)
            } else {
                #expect(result.outcome == .new)
                #expect(result.placement == .handedOff)
                try expectHandedOffAsNew(f, job)
            }
            let row = try #require(await f.incoming().first)
            guard case .failed(let why) = row.state else {
                Issue.record("the laptop's row: \(row.state)")
                return
            }
            #expect(why.contains(WarpSession.offerWithdrawn))
            #expect(row.bytesTransferred == 0)
            #expect(f.received().isEmpty)
            #expect(!updates.sawPull)
            expectLetGo(f)
        }
    }

    // MARK: Finished, not confirmed

    /// A receiver no rule confirms (grpc-java: Warpinator for Android) gets everything, and the
    /// send ends `.finished` without `deliveryConfirmed` after its settle. The sheet keeps the
    /// share for a tap, "Not confirmed; it may have arrived.", records nothing as sent, and does
    /// not take the settle, longer than `stall` here, for a stall.
    @Test func aFinishedSendTheReceiverCannotConfirmWaitsForATap() async throws {
        try await withFixture(autoAccept: true) { f in
            await f.receiver.setStartTransferUserAgentForSheetTest(Fixture.grpcJava)
            let job = try f.stage()
            let updates = Updates()
            let send = try f.makeSend(job) { $0.stall = .seconds(1) }
            let result = await send.run { updates.add($0) }

            #expect(result.outcome == .reached(allWritten: true, stopped: false))
            #expect(result.reason == .unconfirmed)
            #expect(result.placement == .handedOff)
            #expect(updates.all.contains(.finishing))
            let ready = try f.outbox.readJob(job.id, in: .ready)
            #expect(ready.lastKnownState == .failed)
            #expect(ready.reachedTransfer)
            #expect(ready.lastError == SheetPolicy.unconfirmedError)
            #expect(ReofferPolicy.decide(job: ready, currentBoot: currentBootID(), heldTransfer: .none, now: .now,
                                         trigger: .automatic) == .waitForTap)
            #expect(!f.journal.contains(job.id))
            #expect(FileSendEnding.notice(for: result) == .unconfirmed)
            #expect(FileSendEnding.screen(for: result, notified: true) == .unconfirmed)
            expectLetGo(f)
            // It did arrive.
            try await until("the receiver finished") { await f.incoming().first?.state == .finished }
            #expect(f.receivedIntact("photo.bin"))
        }
    }

    // MARK: The waiting screen

    /// An Accept within `quickAccept` (1 s) of the offer shows no waiting screen; a later one shows
    /// it once (flow step 7).
    @Test(arguments: [200, 1500])
    func theWaitingScreenComesOnlyAfterTheQuickAcceptWindow(acceptAfterMilliseconds: Int) async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let send = try f.makeSend(job)
            let running = Task { await send.run { updates.add($0) } }
            try await until("the offer listed") { await !f.waitingRows().isEmpty }
            try await Task.sleep(for: .milliseconds(acceptAfterMilliseconds))
            let row = try #require(await f.waitingRows().first)
            await f.receiver.accept(row.id)

            let result = await running.value
            #expect(result.outcome == .sent)
            let waits = updates.all.filter { $0 == .awaitingAccept }.count
            #expect(waits == (acceptAfterMilliseconds < 1000 ? 0 : 1), "updates \(updates.all)")
            expectLetGo(f)
        }
    }

    // MARK: Stops

    /// The user taps Stop while an automatic stop (a stall) is already cutting the pull: the share
    /// is still kept as stopped, the user's word, not as cut.
    @Test func aStopDuringAnAutomaticStopIsKept() async throws {
        try await withFixture(autoAccept: true) { f in
            let latch = Latch()
            await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
            let job = try f.stage([("video.mov", 40_000_000)])
            let box = Box<FileSend>()
            let stops = Counter()
            let send = try f.makeSend(job) { options in
                options.stall = .seconds(1)
                options.onStep = { step in
                    guard step == .stopping else { return }
                    stops.add()
                    // The stall's stop has begun; Stop comes now.
                    box.current?.stop()
                }
            }
            box.set(send)
            let result = await send.run()
            latch.open()
            #expect(stops.value == 1)
            #expect(result.outcome == .reached(allWritten: false, stopped: true))
            #expect(result.placement == .handedOff)
            let ready = try f.outbox.readJob(job.id, in: .ready)
            #expect(ready.lastKnownState == .stopped)
            #expect(ready.reachedTransfer)
            #expect(FileSendEnding.screen(for: result, notified: false) == .stopped)
            expectLetGo(f)
        }
    }

    enum SettledFirst: String, CaseIterable, Sendable { case handOffNow, expiry, lateTick }

    /// The user taps Stop, and before its StopTransfer goes out a settlement that cannot wait
    /// comes: the host leaves with no activity held, the activity expires, or the sheet is frozen
    /// and the late tick lands first. The share is still kept as stopped, the user's word, rather
    /// than as cut.
    @Test(arguments: SettledFirst.allCases)
    func aStopIsKeptWhenTheShareIsSettledAtOnce(_ first: SettledFirst) async throws {
        try await withFixture(autoAccept: true) { f in
            let latch = Latch()
            await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
            let job = try f.stage([("video.mov", 40_000_000)])
            let updates = Updates()
            let box = Box<FileSend>()
            let settled = Box<FileSend.Result>()
            let send = try f.makeSend(job) { options in
                if first == .lateTick {
                    // Every tick is late: the first, 2.5 s after connecting, finds the sheet frozen.
                    options.tick = .milliseconds(2500)
                    options.frozenAfter = .seconds(2)
                }
                options.onStep = { step in
                    guard step == .stopping, let send = box.current else { return }
                    // The user's stop has begun; it has not cut the pull yet.
                    switch first {
                    case .handOffNow:
                        settled.set(send.handOffNow(.hostLeft))
                    case .expiry:
                        settled.set(send.expire())
                    case .lateTick:
                        // Frozen in the StopTransfer: the tick gets there first, and settles and
                        // tears down by itself. `expire()` then returns how it ended.
                        try? await until("the late tick") { send.isFinishedForTest }
                        settled.set(send.expire())
                    }
                }
            }
            box.set(send)
            let running = Task { await send.run { updates.add($0) } }
            try await until("pulling") { updates.sawPull }
            send.stop()
            let result = await running.value
            latch.open()
            try await until("the settlement returned") { settled.current != nil }
            #expect(settled.current == result)
            #expect(result.outcome == .reached(allWritten: false, stopped: true))
            #expect(result.reason == .stopped)
            #expect(result.placement == .handedOff)
            let ready = try f.outbox.readJob(job.id, in: .ready)
            #expect(ready.lastKnownState == .stopped)
            #expect(ready.reachedTransfer)
            #expect(FileSendEnding.screen(for: result, notified: false) == .stopped)
            expectLetGo(f)
        }
    }

    /// The user taps Stop once an automatic stop (a stall) has cut the pull, before that stop
    /// settles: the share is kept as stopped. `stop()` notes the user's word before it returns.
    @Test func aStopJustAfterAnAutomaticCutIsKept() async throws {
        try await withFixture(autoAccept: true) { f in
            let latch = Latch()
            await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
            let job = try f.stage([("video.mov", 40_000_000)])
            let box = Box<FileSend>()
            let cuts = Counter()
            let send = try f.makeSend(job) { options in
                options.stall = .seconds(1)
                options.onStep = { step in
                    guard step == .cut else { return }
                    cuts.add()
                    // The stall's StopTransfer has returned; it settles as soon as this returns.
                    box.current?.stop()
                }
            }
            box.set(send)
            let result = await send.run()
            latch.open()
            #expect(cuts.value == 1)
            #expect(result.outcome == .reached(allWritten: false, stopped: true))
            #expect(result.reason == .stopped)
            let ready = try f.outbox.readJob(job.id, in: .ready)
            #expect(ready.lastKnownState == .stopped)
            #expect(ready.reachedTransfer)
            #expect(FileSendEnding.screen(for: result, notified: false) == .stopped)
            expectLetGo(f)
        }
    }

    /// Stop after every piece was handed to gRPC, before the sheet has handled the snapshot that
    /// says so: the stop reads the record as it ended, so the share is kept as "Not confirmed; it
    /// may have arrived." rather than "Not sent completely.", and its notification says the same.
    @Test func aStopAfterEveryPieceWentOutSaysItMayHaveArrived() async throws {
        try await withFixture(autoAccept: true) { f in
            // Not confirmed, so the send stays open for its settle (2 s) after the last piece.
            await f.receiver.setStartTransferUserAgentForSheetTest(Fixture.grpcJava)
            let job = try f.stage()
            let held = Latch()
            let allWritten = Counter()
            let send = try f.makeSend(job) { options in
                options.onEvent = { event in
                    guard case .transfer(let t) = event, t.allWritten, t.state == .transferring else { return }
                    allWritten.add()
                    // The sheet does not see it until the test lets it.
                    await held.wait()
                }
            }
            let running = Task { await send.run() }
            try await until("every piece written") { allWritten.value > 0 }
            send.stop()
            let result = await running.value
            held.open()

            #expect(result.outcome == .reached(allWritten: true, stopped: true))
            let ready = try f.outbox.readJob(job.id, in: .ready)
            #expect(ready.lastKnownState == .stopped)
            #expect(ready.lastError == SheetPolicy.unconfirmedError)
            #expect(FileSendEnding.notice(for: result) == .unconfirmed)
            #expect(FileSendEnding.screen(for: result, notified: true) == .stopped)
            expectLetGo(f)
        }
    }

    // MARK: Teardown

    /// `abortNow` waits at most 500 ms for the sockets to close. With the TLS listener's event loop
    /// busy for longer, the listener is still open when it returns; `run` still returns only once
    /// it has closed, so `completeRequest`, which follows, never comes while the app's port is held.
    @Test func runReturnsOnlyOnceThePortsAreFree() async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let send = try f.makeSend(job)
            let running = Task { await send.run { updates.add($0) } }
            try await until("waiting for Accept") { updates.sawWaiting }
            let session = try #require(send.sessionForTest)
            #expect(await session.blockListenerLoopForSheetTest(for: .milliseconds(1500)))
            try await Task.sleep(for: .milliseconds(50))
            let expired = send.expire()
            let listenerOpenAfterAbort = !TestPorts.canBind(f.port)
            let result = await running.value
            #expect(TestPorts.canBind(f.port), "run returned with the TLS port still bound")
            #expect(result == expired)
            #expect(result.outcome == .new)
            // The case this guards: `abortNow` returned before the listener closed.
            #expect(listenerOpenAfterAbort)
            expectLetGo(f)
        }
    }
}

extension SheetSendSuites {
    /// The pure parts the extension's glue follows: its last screen and notification
    /// (`FileSendEnding`), and what the host's events do (`HostWatch`).
    @Suite struct EndingTests {
        static let job = OutboxJob(id: UUID(), target: OutboxJob.Target(peer: "laptop", title: "Laptop", address: nil),
                                   payload: .files([OutboxJob.File(name: "a.jpg", bytes: 1, uti: "public.jpeg")]),
                                   compress: false)

        func result(_ outcome: FileSendGate.Outcome, _ reason: FileSend.Reason, offered: Bool = true,
                    placement: FileSend.Result.Placement = .handedOff) -> FileSend.Result {
            FileSend.Result(outcome: outcome, placement: placement, reason: reason, job: Self.job, offered: offered)
        }

        /// What was pulled: the notification follows job.json's lastError, whatever the screen.
        @Test func aPulledShareIsAnnouncedAsItsJobSays() {
            let cases: [(FileSendGate.Outcome, FileSendEnding.Notice, FileSendEnding.Screen)] = [
                (.reached(allWritten: true, stopped: true), .unconfirmed, .stopped),
                (.reached(allWritten: true, stopped: false), .unconfirmed, .unconfirmed),
                (.reached(allWritten: false, stopped: true), .notCompleted, .stopped),
                (.reached(allWritten: false, stopped: false), .notCompleted, .notCompleted),
            ]
            for (outcome, notice, screen) in cases {
                let r = result(outcome, .stopped)
                #expect(FileSendEnding.notice(for: r) == notice, "\(outcome)")
                #expect(FileSendEnding.screen(for: r, notified: true) == screen, "\(outcome)")
                guard case .reached(let allWritten, let stopped) = outcome else { continue }
                // As SheetPolicy writes it.
                guard case .handOff(let cut) = SheetPolicy.settlement(of: Self.job, after: outcome) else {
                    Issue.record("not handed off: \(outcome)")
                    continue
                }
                #expect((cut.lastError == SheetPolicy.unconfirmedError) == (notice == .unconfirmed), "\(outcome)")
                #expect((cut.lastKnownState == .stopped) == stopped, "\(outcome) \(allWritten)")
            }
        }

        /// An offer withdrawn before an Accept says so; an offer that failed, or a pull that was
        /// refused, does not claim that the device has not accepted.
        @Test func anOfferThatEndedForTheAppSaysWhatHappened() {
            let withdrawn: [FileSend.Reason] = [.handOff(.hostLeft), .handOff(.resignedActive),
                                                .handOff(.networkWanted), .handOff(.addressChanged), .expired]
            for reason in withdrawn {
                #expect(FileSendEnding.notice(for: result(.new, reason)) == .waiting, "\(reason)")
                #expect(FileSendEnding.screen(for: result(.new, reason), notified: true) == .notAccepted, "\(reason)")
            }
            let other: [FileSend.Reason] = [.offerFailed("deadline"), .pullRefused, .frozen, .leaseLost]
            for reason in other {
                #expect(FileSendEnding.notice(for: result(.new, reason)) == .ready, "\(reason)")
                #expect(FileSendEnding.screen(for: result(.new, reason), notified: true) == .queued, "\(reason)")
            }
        }

        /// "Tap the notification to keep going" only when a notification is up; never for a share
        /// the app took over, which the sheet does not announce.
        @Test func continuingInTheAppPointsAtANotificationOnlyIfOneIsUp() {
            for why in [FileSend.HandOff.continueInApp, .dismissed] {
                let r = result(.new, .handOff(why))
                #expect(FileSendEnding.notice(for: r) == .waiting)
                #expect(FileSendEnding.screen(for: r, notified: true) == .continuedInApp)
                #expect(FileSendEnding.screen(for: r, notified: false) == .queued)
                for placement in [FileSend.Result.Placement.takenOver, .leftForTakeover] {
                    let gone = result(.new, .handOff(why), placement: placement)
                    #expect(FileSendEnding.notice(for: gone) == nil)
                    #expect(FileSendEnding.screen(for: gone, notified: false) == .queued)
                }
            }
        }

        @Test func theOtherEndings() {
            #expect(FileSendEnding.notice(for: result(.sent, .delivered, placement: .removed)) == nil)
            #expect(FileSendEnding.screen(for: result(.sent, .delivered, placement: .removed), notified: false) == .sent)
            #expect(FileSendEnding.notice(for: result(.declined, .declined, placement: .removed)) == nil)
            #expect(FileSendEnding.screen(for: result(.declined, .declined, placement: .removed), notified: false) == .declined)
            #expect(FileSendEnding.screen(for: result(.discarded, .cancelled, placement: .removed), notified: false) == .closed)
            let unsent = result(.new, .unreachable("refused"), offered: false, placement: .committed)
            #expect(FileSendEnding.notice(for: unsent) == .ready)
            #expect(FileSendEnding.screen(for: unsent, notified: false) == .asCommitted)
            let unsentTaken = result(.new, .frozen, offered: false, placement: .takenOver)
            #expect(FileSendEnding.notice(for: unsentTaken) == nil)
            #expect(FileSendEnding.screen(for: unsentTaken, notified: false) == .queued)
            #expect(FileSendEnding.screen(for: result(.new, .abandoned, placement: .abandoned), notified: false) == .interrupted)
            #expect(FileSendEnding.screen(for: result(.new, .holdFailed("x"), placement: .failed("x")), notified: false) == .failed)
        }

        @Test func theNotificationsRead() {
            let one = FileSendEnding.text(for: .notCompleted, summary: "Photo", items: 1, device: "thinkbook",
                                          appName: "Warp Transfer")
            #expect(one.body == "Photo wasn't sent completely to thinkbook. Tap to send again.")
            let three = FileSendEnding.text(for: .notCompleted, summary: "3 photos", items: 3, device: "thinkbook",
                                            appName: "Warp Transfer")
            #expect(three.body == "3 photos weren't sent completely to thinkbook. Tap to send again.")
            let waiting = FileSendEnding.text(for: .waiting, summary: "Video", items: 1, device: "thinkbook",
                                              appName: "Warp Transfer")
            #expect(waiting.body == "Waiting for thinkbook. Tap to send the video from Warp Transfer.")
            let unconfirmed = FileSendEnding.text(for: .unconfirmed, summary: "report.pdf", items: 1, device: "thinkbook",
                                                  appName: "Warp Transfer")
            #expect(unconfirmed.title == "Not confirmed")
            #expect(unconfirmed.body == "Not confirmed by thinkbook; report.pdf may have arrived. Tap to send again.")
            let ready = FileSendEnding.text(for: .ready, summary: "2 videos", items: 2, device: "thinkbook",
                                            appName: "Warp Transfer")
            #expect(ready.title == "Ready to send")
            #expect(ready.body == "2 videos to thinkbook. Tap to send.")
        }

        /// Without an expiring activity, leaving or resigning active settles at once; with one,
        /// leaving hands off gently and resigning active does nothing. A share of files starts
        /// only while the host is active: not after a resign-active, and not on the way back from
        /// the background until the host is active again.
        @Test func theHostsEvents() {
            var host = HostWatch()
            #expect(host.mayStartFileSend)
            #expect(host.record(.willResignActive, activityHeld: true) == .none)
            #expect(!host.mayStartFileSend)
            // A resign-active and back (Control Center opened and closed).
            #expect(host.record(.didBecomeActive, activityHeld: true) == .none)
            #expect(host.mayStartFileSend)
            #expect(host.record(.willResignActive, activityHeld: false) == .handOffNow(.resignedActive))
            #expect(!host.mayStartFileSend)
            #expect(host.record(.didEnterBackground, activityHeld: true) == .handOff(.hostLeft))
            #expect(!host.mayStartFileSend)
            #expect(host.record(.didEnterBackground, activityHeld: false) == .handOffNow(.hostLeft))
            #expect(host.record(.willEnterForeground, activityHeld: false) == .none)
            #expect(!host.mayStartFileSend, "still inactive until DidBecomeActive")
            #expect(host.record(.didBecomeActive, activityHeld: false) == .none)
            #expect(host.mayStartFileSend)
            // A DidEnterBackground with no resign-active before it.
            _ = host.record(.didEnterBackground, activityHeld: true)
            #expect(!host.mayStartFileSend)
            #expect(host.record(.didBecomeActive, activityHeld: true) == .none)
            #expect(host.mayStartFileSend)
        }
    }
}
