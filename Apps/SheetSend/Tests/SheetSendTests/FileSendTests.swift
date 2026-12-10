// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization
import Testing
@testable import OutboxKit
@testable import SheetSend
@testable import WarpCore

extension SheetSendSuites {
    /// The share sheet sending files itself (vault 18.10, step 2), against our own receiver on
    /// loopback, with a temporary App Group root and OutboxKit's takeover as the app. Every test checks
    /// where the job ended up, what the receiver has, and that the ports are free.
    @Suite struct FileSendTests {
        func withFixture(autoAccept: Bool, _ body: (Fixture) async throws -> Void) async throws {
            try await Fixture.with(autoAccept: autoAccept, body)
        }

        /// The sheet's ports are free and its lease released.
        func expectLetGo(_ f: Fixture, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(TestPorts.canBind(f.port), "TLS port still bound", sourceLocation: sourceLocation)
            #expect(TestPorts.canBind(f.port + 1), "registration port still bound", sourceLocation: sourceLocation)
            let lease = f.leaseFile.read()
            #expect(lease == nil || lease?.stage == .released, "lease \(String(describing: lease))",
                    sourceLocation: sourceLocation)
        }

        /// The job is in ready/ as new with no key: the app sends it by itself, under a new key.
        func expectHandedOffAsNew(_ f: Fixture, _ job: OutboxJob, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let ready = try f.outbox.readJob(job.id, in: .ready)
            #expect(ready.lastKnownState == .new, sourceLocation: sourceLocation)
            #expect(ready.offer == nil, sourceLocation: sourceLocation)
            #expect(!ready.reachedTransfer, sourceLocation: sourceLocation)
            #expect(ReofferPolicy.decide(job: ready, currentBoot: currentBootID(), heldTransfer: .none, now: .now,
                                         trigger: .automatic) == .offer(reuseKey: nil), sourceLocation: sourceLocation)
            #expect(f.outbox.place(of: job.id) == .ready, sourceLocation: sourceLocation)
        }

        // MARK: Delivered

        /// Auto-accept: pulled at once, finished with `deliveryConfirmed`, recorded in SentFiles,
        /// the job removed, the receiver byte-identical; the ports free, the lease released and
        /// net.released posted.
        @Test func anAutoAcceptingReceiverGetsItAllAndTheJobGoes() async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage([("photo.bin", 2_000_000), ("notes.txt", 5_000)])
                let released = Counter(), changed = Counter()
                let releasedObserver = try OutboxSignalObserver(name: f.names.released, queue: .global()) { released.add() }
                let changedObserver = try OutboxSignalObserver(name: f.names.outbox, queue: .global()) { changed.add() }
                defer { releasedObserver.cancel(); changedObserver.cancel() }
                let updates = Updates()
                let send = try f.makeSend(job)
                let result = await send.run { updates.add($0) }

                #expect(result.outcome == .sent)
                #expect(result.reason == .delivered)
                #expect(result.placement == .removed)
                #expect(result.offered)
                #expect(result.job.lastKnownState == .finished)
                #expect(f.outbox.place(of: job.id) == nil)
                #expect(!FileManager.default.fileExists(atPath: f.outbox.jobURL(job.id, in: .staging).path))
                let record = try #require(f.journal.pending().records.first)
                #expect(record.id == job.id)
                #expect(record.peer == f.receiver.connectID.rawValue)
                #expect(record.items == 2)
                #expect(record.bytes == 2_005_000)
                #expect(updates.sawPull)
                #expect(!updates.sawWaiting)
                expectLetGo(f)
                try await until("net.released and the outbox signal") { released.value == 1 && changed.value >= 1 }

                try await until("the receiver finished") { await f.incoming().first?.state == .finished }
                #expect(f.received() == ["notes.txt", "photo.bin"])
                #expect(f.receivedIntact("photo.bin"))
                #expect(f.receivedIntact("notes.txt"))
                // The app's sweep finds nothing to take over, and the record keeps nothing alive.
                let report = f.appTakesOver(after: 60)
                #expect(report.takenOver.isEmpty && report.kept.isEmpty)
            }
        }

        // MARK: The receiver asks

        /// The receiver asks, and the sheet hands the share to the app before any Accept: the offer is
        /// withdrawn (the laptop's row reads cancelled by the sender, so it can no longer be
        /// accepted), the job goes to ready/ as new with no key, and the screen gets `.settling`
        /// last. An Accept that races the withdrawal is `anAcceptAfterTheWithdrawalIsRefused`.
        @Test(arguments: [FileSend.HandOff.continueInApp, .dismissed, .hostLeft, .resignedActive])
        func aHandOffBeforeAcceptGivesTheAppANewJob(_ why: FileSend.HandOff) async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("waiting for Accept") { updates.sawWaiting }
                let row = try #require(await f.waitingRows().first)

                send.handOff(why)
                let result = await running.value
                #expect(result.outcome == .new)
                #expect(result.reason == .handOff(why))
                #expect(result.placement == .handedOff)
                #expect(result.offered)
                #expect(updates.all.last == .settling)
                try expectHandedOffAsNew(f, job)
                expectLetGo(f)
                try await until("the row withdrawn") { await f.incoming().first { $0.id == row.id }?.state == .cancelledBySender }
                #expect(f.received().isEmpty)
                #expect(await f.incoming().first?.bytesTransferred == 0)
            }
        }

        /// Declined on the laptop: the job is removed, as the app does, and nothing is recorded sent.
        @Test func aDeclineRemovesTheJob() async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("waiting for Accept") { updates.sawWaiting }
                let row = try #require(await f.waitingRows().first)
                await f.receiver.decline(row.id)

                let result = await running.value
                #expect(result.outcome == .declined)
                #expect(result.placement == .removed)
                #expect(f.outbox.place(of: job.id) == nil)
                #expect(!f.journal.contains(job.id))
                #expect(f.received().isEmpty)
                expectLetGo(f)
            }
        }

        /// Cancel while waiting drops the share: removed, the row withdrawn, nothing received.
        @Test func cancelWhileWaitingDiscardsTheShare() async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("waiting for Accept") { updates.sawWaiting }
                let row = try #require(await f.waitingRows().first)
                send.cancel()

                let result = await running.value
                #expect(result.outcome == .discarded)
                #expect(result.reason == .cancelled)
                #expect(result.placement == .removed)
                #expect(f.outbox.place(of: job.id) == nil)
                expectLetGo(f)
                try await until("the row withdrawn") { await f.incoming().first { $0.id == row.id }?.state == .cancelledBySender }
                #expect(f.received().isEmpty)
            }
        }

        /// Cancel before anything was offered (the session just bound): dropped, and the receiver
        /// never hears of it.
        @Test func cancelWhileConnectingOffersNothing() async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage()
                let box = Box<FileSend>()
                let send = try f.makeSend(job) { options in
                    options.onStep = { step in if step == .bound { box.current?.cancel() } }
                }
                box.set(send)
                let result = await send.run()
                #expect(result.outcome == .discarded)
                #expect(result.placement == .removed)
                #expect(!result.offered)
                #expect(f.outbox.place(of: job.id) == nil)
                expectLetGo(f)
                #expect(await f.incoming().isEmpty)
            }
        }

        // MARK: Stopped, cut

        /// Stop during the pull: cut, and kept as stopped with `reachedTransfer`, which the app sends
        /// again only on a tap, under a new key. The receiver keeps nothing of a cut item.
        @Test func stopMidPullKeepsItForATap() async throws {
            try await withFixture(autoAccept: true) { f in
                let latch = Latch()
                await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
                let job = try f.stage([("video.mov", 40_000_000)])
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("pulling") { updates.sawPull }
                send.stop()

                let result = await running.value
                #expect(result.outcome == .reached(allWritten: false, stopped: true))
                #expect(result.reason == .stopped)
                #expect(result.placement == .handedOff)
                let ready = try f.outbox.readJob(job.id, in: .ready)
                #expect(ready.lastKnownState == .stopped)
                #expect(ready.reachedTransfer)
                #expect(ready.lastError == SheetPolicy.notCompletedError)
                #expect(ReofferPolicy.decide(job: ready, currentBoot: currentBootID(), heldTransfer: .none, now: .now,
                                             trigger: .automatic) == .waitForTap)
                #expect(ReofferPolicy.decide(job: ready, currentBoot: currentBootID(), heldTransfer: .none, now: .now,
                                             trigger: .userTap) == .offer(reuseKey: nil))
                expectLetGo(f)
                latch.open()
                try await until("the receiver let go") { await f.incoming().first?.state.isActive == false }
                #expect(f.received().isEmpty)
            }
        }

        /// The host leaves mid-pull: with little left the pull finishes under the activity ("Sent");
        /// with more left than `finishIfLeft` it is stopped cleanly and kept for a tap.
        @Test(arguments: [true, false])
        func theHostLeavingMidPull(shortLeft: Bool) async throws {
            try await withFixture(autoAccept: true) { f in
                let latch = Latch()
                if shortLeft {
                    await f.receiver.setAfterPieceForSheetTest { try await Task.sleep(for: .milliseconds(100)) }
                } else {
                    await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
                }
                let job = try f.stage([("clip.mov", shortLeft ? 4_000_000 : 40_000_000)])
                let updates = Updates()
                let send = try f.makeSend(job) { options in
                    if !shortLeft { options.finishIfLeft = .zero }
                }
                let running = Task { await send.run { updates.add($0) } }
                try await until("pulling") { updates.sawPull }
                send.handOff(.hostLeft)

                let result = await running.value
                if shortLeft {
                    #expect(result.outcome == .sent)
                    try await until("the receiver finished") { await f.incoming().first?.state == .finished }
                    #expect(f.receivedIntact("clip.mov"))
                } else {
                    #expect(result.outcome == .reached(allWritten: false, stopped: false))
                    #expect(result.reason == .handOff(.hostLeft))
                    let ready = try f.outbox.readJob(job.id, in: .ready)
                    #expect(ready.reachedTransfer)
                    #expect(ready.lastKnownState == .failed)
                    latch.open()
                }
                expectLetGo(f)
            }
        }

        /// A pull with no progress for `stall` is cut and kept for a tap (flow step 8).
        @Test func aStalledPullIsCut() async throws {
            try await withFixture(autoAccept: true) { f in
                let latch = Latch()
                await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
                let job = try f.stage([("video.mov", 40_000_000)])
                let send = try f.makeSend(job) { $0.stall = .seconds(1) }
                // A safety net: a sheet that never notices the stall gets its pull back after 6 s
                // and ends some other way, rather than hanging the run.
                let net = Task {
                    try? await Task.sleep(for: .seconds(6))
                    latch.open()
                }
                defer { net.cancel() }
                let started = ContinuousClock.now
                let result = await send.run()
                #expect(ContinuousClock.now - started < .seconds(8))
                #expect(result.outcome == .reached(allWritten: false, stopped: false))
                #expect(result.reason == .stalled)
                let ready = try f.outbox.readJob(job.id, in: .ready)
                #expect(ready.reachedTransfer)
                #expect(ready.lastError == SheetPolicy.notCompletedError)
                expectLetGo(f)
                latch.open()
            }
        }

        // MARK: Nothing offered

        enum ProbeCase: String, CaseIterable, Sendable {
            case closedPort, wrongGroupCode, anotherHost, noGroupCode
        }

        /// The probe fails with no port bound: nothing leased, held or bound, and the share is
        /// committed for the app as today, new with no key.
        @Test(arguments: ProbeCase.allCases)
        func aFailedProbeBindsNothing(_ probe: ProbeCase) async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage()
                let steps = Mutex<[FileSend.Step]>([])
                var route = f.route
                var code: String? = "SheetGroup"
                switch probe {
                case .closedPort: route.authPort = TestPorts.takePair() + 1
                case .wrongGroupCode: code = "AnotherGroup"
                case .anotherHost: route.hostname = "elsewhere"
                case .noGroupCode: code = nil
                }
                let send = try f.makeSend(job, groupCode: code, route: route) { options in
                    options.onStep = { step in steps.withLock { $0.append(step) } }
                }
                let started = ContinuousClock.now
                let result = await send.run()
                #expect(ContinuousClock.now - started < .seconds(3))
                #expect(result.outcome == .new)
                #expect(result.placement == .committed)
                #expect(!result.offered)
                if probe == .noGroupCode {
                    #expect(result.reason == .noGroupCode)
                } else if case .unreachable = result.reason {
                } else {
                    Issue.record("reason \(result.reason)")
                }
                #expect(steps.withLock { $0 } == [.probing, .settling])
                #expect(send.sessionForTest == nil)
                #expect(f.leaseFile.read() == nil)
                try expectHandedOffAsNew(f, job)
                #expect(await f.receiver.peers().isEmpty)
            }
        }

        /// The app holds the ports (it is stopping, or frozen with them): the sheet's bind fails, it
        /// dials nothing, and the job it held goes to the app as new.
        @Test func aLostBindHandsTheShareToTheApp() async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage()
                let app = try #require(try await f.startApp())
                let send = try f.makeSend(job)
                let result = await send.run()
                // The app still holds and answers on its ports.
                let appStatus = await app.statusForSheetTest
                await app.stop()
                #expect(result.outcome == .new)
                guard case .bindFailed = result.reason else {
                    Issue.record("reason \(result.reason)")
                    return
                }
                #expect(result.placement == .handedOff)
                try expectHandedOffAsNew(f, job)
                #expect(f.leaseFile.read()?.stage == .released)
                #expect(await f.receiver.peers().isEmpty)
                guard case .running = appStatus else {
                    Issue.record("the app's session was disturbed: \(appStatus)")
                    return
                }
            }
        }

        /// Not online in time after registering: nothing offered, the held job goes to the app. (A
        /// zero deadline: on loopback the laptop is online within milliseconds.)
        @Test func notOnlineInTimeHandsTheShareToTheApp() async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage()
                let send = try f.makeSend(job) { $0.online = .zero }
                let result = await send.run()
                #expect(result.outcome == .new)
                guard case .notOnline = result.reason else { Issue.record("reason \(result.reason)"); return }
                #expect(result.placement == .handedOff)
                #expect(!result.offered)
                try expectHandedOffAsNew(f, job)
                expectLetGo(f)
                #expect(await f.incoming().isEmpty)
            }
        }

        /// The laptop goes away between the probe and the registration: the registration fails, and
        /// the sheet gives up at once rather than at the 6 s deadline.
        @Test func aFailedRegistrationEndsAtOnce() async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage()
                let receiver = f.receiver
                let send = try f.makeSend(job) { options in
                    options.onStep = { step in if step == .bound { await receiver.stop() } }
                }
                let started = ContinuousClock.now
                let result = await send.run()
                #expect(ContinuousClock.now - started < .seconds(5))
                #expect(result.outcome == .new)
                guard case .notOnline = result.reason else { Issue.record("reason \(result.reason)"); return }
                try expectHandedOffAsNew(f, job)
                expectLetGo(f)
            }
        }

        /// Another sheet holds a live lease: nothing bound, the share committed as new.
        @Test func aBusyLeaseCommitsTheShare() async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage()
                let other = SheetLease(job: UUID(), renewedAt: .now, pid: 1)
                #expect(try f.leaseFile.acquire(other) == .acquired)
                let send = try f.makeSend(job)
                let result = await send.run()
                #expect(result.outcome == .new)
                #expect(result.reason == .busy)
                #expect(result.placement == .committed)
                #expect(send.sessionForTest == nil)
                #expect(f.leaseFile.read() == other)
                try expectHandedOffAsNew(f, job)
            }
        }

        // MARK: net.wanted, address changes

        /// net.wanted while waiting for Accept: handed off at once. The app posts it every second;
        /// every post after the first changes nothing.
        @Test func netWantedWhileWaitingHandsOff() async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("waiting for Accept") { updates.sawWaiting }
                for _ in 0..<3 { OutboxSignal.post(name: f.names.wanted) }
                let result = await running.value
                #expect(result.outcome == .new)
                #expect(result.reason == .handOff(.networkWanted))
                #expect(result.placement == .handedOff)
                for _ in 0..<3 { OutboxSignal.post(name: f.names.wanted) }
                send.handOff(.networkWanted)
                try await Task.sleep(for: .milliseconds(200))
                try expectHandedOffAsNew(f, job)
                expectLetGo(f)
                try await until("the row withdrawn") { await f.incoming().first?.state == .cancelledBySender }
            }
        }

        /// net.wanted while pulling: the pull finishes ("Sent"), however often the app asks, also
        /// with most of it still to go (the receiver holds it while the app asks).
        @Test func netWantedWhilePullingFinishes() async throws {
            try await withFixture(autoAccept: true) { f in
                let latch = Latch()
                await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
                let job = try f.stage([("clip.mov", 40_000_000)])
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("pulling") { updates.sawPull }
                let asking = Task {
                    while !Task.isCancelled {
                        OutboxSignal.post(name: f.names.wanted)
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                try await Task.sleep(for: .milliseconds(700))
                // Asked seven times with most of it left: still pulling, nothing written down.
                #expect(!updates.all.contains(.finishing))
                guard case .pulling = send.stage else {
                    Issue.record("not pulling after net.wanted: \(send.stage)")
                    latch.open()
                    asking.cancel()
                    _ = await running.value
                    return
                }
                latch.open()
                let result = await running.value
                asking.cancel()
                #expect(result.outcome == .sent)
                #expect(result.placement == .removed)
                try await until("the receiver finished") { await f.incoming().first?.state == .finished }
                #expect(f.receivedIntact("clip.mov"))
                expectLetGo(f)
            }
        }

        /// An address change while waiting (`addressChanges`) that takes the session's own address
        /// to the receiver hands the share off.
        @Test func anAddressChangeHandsOff() async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("waiting for Accept") { updates.sawWaiting }
                let session = try #require(send.sessionForTest)
                // 127.0.0.1, the address the session reaches the receiver from, is gone.
                await session.setCurrentAddressesForSheetTest { [IPAddress("10.9.8.7")!] }
                await session.restartIfAddressesChanged()
                let result = await running.value
                #expect(result.outcome == .new)
                #expect(result.reason == .handOff(.addressChanged))
                try expectHandedOffAsNew(f, job)
                expectLetGo(f)
            }
        }

        // MARK: Expiry

        enum ExpiryStage: String, CaseIterable, Sendable { case preparing, connecting, offered, pulling }

        /// The activity expires at each stage. `expire()` settles synchronously for the stage reached
        /// (before the pull: new; pulling: reached) and the ports are free the moment it returns.
        @Test(arguments: ExpiryStage.allCases)
        func anExpirySettlesByStageAndFreesThePortsAtOnce(_ stage: ExpiryStage) async throws {
            try await withFixture(autoAccept: stage == .pulling) { f in
                let latch = Latch()
                if stage == .pulling { await f.receiver.setAfterPieceForSheetTest { await latch.wait() } }
                let job = try f.stage(stage == .pulling ? [("video.mov", 40_000_000)] : [("photo.bin", 300_000)])
                let box = Box<FileSend>()
                let expired = Box<FileSend.Result>()
                let portsFree = Mutex<Bool?>(nil)
                let at: FileSend.Step = switch stage {
                case .preparing: .probing
                case .connecting: .bound
                case .offered: .offered
                case .pulling: .pulling
                }
                let port = f.port
                let send = try f.makeSend(job) { options in
                    options.onStep = { step in
                        guard step == at, let send = box.current else { return }
                        if step == .offered {
                            // Let the laptop list it first.
                            try? await Task.sleep(for: .milliseconds(200))
                        }
                        expired.set(send.expire())
                        portsFree.withLock { $0 = TestPorts.canBind(port) && TestPorts.canBind(port + 1) }
                    }
                }
                box.set(send)
                let result = await send.run()
                // `run` can return while the hook's own `expire()` is still handing its result back.
                try await until("the expiry handler returned") { portsFree.withLock { $0 } != nil }
                #expect(expired.current == result)
                #expect(portsFree.withLock { $0 } == true)
                #expect(result.reason == .expired)
                switch stage {
                case .preparing:
                    #expect(result.outcome == .new)
                    #expect(result.placement == .committed)
                    #expect(send.sessionForTest == nil)
                    try expectHandedOffAsNew(f, job)
                case .connecting:
                    #expect(result.outcome == .new)
                    #expect(result.placement == .handedOff)
                    try expectHandedOffAsNew(f, job)
                    #expect(await f.incoming().isEmpty)
                case .offered:
                    #expect(result.outcome == .new)
                    #expect(result.placement == .handedOff)
                    try expectHandedOffAsNew(f, job)
                    // The laptop's row can no longer be pulled: the sheet's listeners are gone, so
                    // its StartTransfer fails at connect. (A StartTransfer that reaches a sheet
                    // that has settled is `anAcceptAfterTheWithdrawalIsRefused`.)
                    let row = try #require(await f.waitingRows().first, "the offer was not waiting on the laptop")
                    await f.receiver.accept(row.id)
                    try await until("the laptop's pull failed") {
                        if case .failed = await f.incoming().first(where: { $0.id == row.id })?.state { true } else { false }
                    }
                    #expect(await f.incoming().first { $0.id == row.id }?.bytesTransferred == 0)
                    #expect(f.received().isEmpty)
                case .pulling:
                    #expect(result.outcome == .reached(allWritten: false, stopped: false))
                    #expect(result.placement == .handedOff)
                    let ready = try f.outbox.readJob(job.id, in: .ready)
                    #expect(ready.reachedTransfer)
                    #expect(ready.lastKnownState == .failed)
                    #expect(ReofferPolicy.decide(job: ready, currentBoot: currentBootID(), heldTransfer: .none,
                                                 now: .now, trigger: .automatic) == .waitForTap)
                    latch.open()
                    try await until("the receiver let go") { await f.incoming().first?.state.isActive == false }
                    #expect(f.received().isEmpty)
                }
                expectLetGo(f)
            }
        }

        // MARK: Frozen

        /// A pull that comes more than `frozenAfter` after the last tick (the sheet was frozen) is
        /// refused with no byte sent, and the share goes to the app as new.
        @Test func aPullAfterATickGapIsRefused() async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let updates = Updates()
                let send = try f.makeSend(job) { options in
                    options.tick = .seconds(60)
                    options.frozenAfter = .seconds(1)
                }
                let running = Task { await send.run { updates.add($0) } }
                try await until("waiting for Accept") { updates.sawWaiting }
                let row = try #require(await f.waitingRows().first)
                try await Task.sleep(for: .milliseconds(1200))
                await f.receiver.accept(row.id)

                let result = await running.value
                #expect(result.outcome == .new)
                #expect(result.reason == .pullRefused)
                #expect(result.placement == .handedOff)
                try expectHandedOffAsNew(f, job)
                try await until("the laptop's pull refused") {
                    if case .failed = await f.incoming().first?.state { true } else { false }
                }
                guard case .failed(let why) = await f.incoming().first?.state else { return }
                #expect(why.contains(WarpSession.offerWithdrawn))
                #expect(await f.incoming().first?.bytesTransferred == 0)
                #expect(f.received().isEmpty)
                expectLetGo(f)
            }
        }

        /// A tick that comes too late expires the share by itself (flow step 12).
        @Test func aLateTickExpiresTheShare() async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let send = try f.makeSend(job) { options in
                    options.tick = .milliseconds(1500)
                    options.frozenAfter = .seconds(1)
                }
                let result = await send.run()
                #expect(result.outcome == .new)
                #expect(result.reason == .frozen)
                #expect(result.placement == .handedOff)
                try expectHandedOffAsNew(f, job)
                expectLetGo(f)
            }
        }

        // MARK: The app took over

        /// The app takes the job over while the laptop still asks (the sheet frozen past 30 s, say):
        /// an Accept then finds the folder gone, the pull is refused, the sheet ends taken over, and
        /// the app's own offer is the one copy.
        @Test func aJobTakenOverIsNeverPulledFromTheSheet() async throws {
            try await withFixture(autoAccept: false) { f in
                let job = try f.stage()
                let updates = Updates()
                let send = try f.makeSend(job)
                let running = Task { await send.run { updates.add($0) } }
                try await until("waiting for Accept") { updates.sawWaiting }
                let report = f.appTakesOver(after: 31)
                #expect(report.takenOver.map(\.id) == [job.id])
                let row = try #require(await f.waitingRows().first)
                await f.receiver.accept(row.id)

                let result = await running.value
                #expect(result.outcome == .new)
                #expect(result.placement == .takenOver)
                #expect(f.received().isEmpty)
                let drain = try await f.appDrains(acceptAll: true)
                #expect(drain.decisions[job.id] == .offer(reuseKey: nil))
                try await until("one copy") { f.received().count == 1 }
                try await Task.sleep(for: .milliseconds(300))
                #expect(f.received() == ["photo.bin"])
                #expect(f.receivedIntact("photo.bin"))
            }
        }

        /// Killed between the lease and the hold, the share is still in staging/: the sheet's
        /// interrupted-share path, as for a kill while staging. Nothing reaches the receiver and the
        /// app has nothing to take over.
        @Test func aKillBeforeTheHoldLeavesTheStagingFolder() async throws {
            try await withFixture(autoAccept: true) { f in
                let job = try f.stage()
                let box = Box<FileSend>()
                let send = try f.makeSend(job) { options in
                    options.onStep = { step in if step == .leased { box.current?.killForTest() } }
                }
                box.set(send)
                let result = await send.run()
                #expect(result.placement == .abandoned)
                #expect(FileManager.default.fileExists(atPath: f.outbox.jobURL(job.id, in: .staging).path))
                let report = f.appTakesOver(after: 31)
                #expect(report.takenOver.isEmpty)
                #expect(f.outbox.place(of: job.id) == nil)
                #expect(await f.incoming().isEmpty)
            }
        }
    }
}
