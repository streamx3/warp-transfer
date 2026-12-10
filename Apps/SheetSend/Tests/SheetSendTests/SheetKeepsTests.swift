// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization
import Testing
@testable import OutboxKit
@testable import SheetSend
@testable import WarpCore

/// The owner's rule (2026-12-10): while the sheet is on screen a share goes from the sheet, never
/// to the app or the outbox; leaving it drops the share unless "Finish in Warp Transfer" is on.
/// `FileSend.Request.keepsShare` keeps the share in staging/ (`restaged`); `FileSendEnding.next`
/// says what the sheet does next.
extension SheetSendSuites.FileSendTests {
    /// Nothing for the app: not in ready/, sheet/ or sending/; still staged for the sheet.
    func expectKeptForTheSheet(_ f: Fixture, _ job: OutboxJob, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(f.outbox.place(of: job.id) == nil, sourceLocation: sourceLocation)
        #expect(f.outbox.jobs(in: .ready).jobs.isEmpty, sourceLocation: sourceLocation)
        #expect(FileManager.default.fileExists(atPath: f.outbox.jobURL(job.id, in: .staging).path),
                sourceLocation: sourceLocation)
    }

    /// The sheet's keep rule, as `ShareModel` builds it: kept unless the user left with the setting on.
    static func keeps(settingOn: Bool) -> @Sendable (FileSend.Reason) -> Bool {
        { reason in !(FileSendEnding.isLeave(reason) && settingOn) }
    }

    /// The device does not answer, then does: the first attempt keeps the share (retry, nothing
    /// offered, nothing for the app), the second sends it, and the receiver has exactly one copy.
    @Test func unreachableThenReachableSendsExactlyOnce() async throws {
        try await withFixture(autoAccept: true) { f in
            let job = try f.stage()
            var closed = f.route
            closed.authPort = TestPorts.takePair() + 1
            let first = await (try f.makeSend(job, route: closed, keeping: Self.keeps(settingOn: false))).run()
            #expect(first.outcome == .new)
            #expect(first.placement == .restaged)
            #expect(!first.offered)
            #expect(FileSendEnding.next(for: first, left: false) == .retry(.device))
            #expect(FileSendEnding.notice(for: first) == nil)
            expectKeptForTheSheet(f, job)
            expectLetGo(f)

            let second = await (try f.makeSend(job, keeping: Self.keeps(settingOn: false))).run()
            #expect(second.outcome == .sent)
            #expect(second.placement == .removed)
            #expect(FileSendEnding.next(for: second, left: false) == .ended)
            try await until("the receiver finished") { await f.incoming().first?.state == .finished }
            #expect(f.received() == ["photo.bin"])
            #expect(f.receivedIntact("photo.bin"))
            #expect(await f.incoming().count == 1)
            #expect(f.outbox.place(of: job.id) == nil)
            #expect(f.outbox.jobs(in: .ready).jobs.isEmpty)
        }
    }

    /// The app holds the ports (bind fails after the hold): the held job goes back to staging/, not
    /// to ready/, and is retried; once the app has let go, the next attempt sends it once.
    @Test func aLostBindIsKeptAndRetried() async throws {
        try await withFixture(autoAccept: true) { f in
            let job = try f.stage()
            let app = try #require(try await f.startApp())
            let first = await (try f.makeSend(job, keeping: Self.keeps(settingOn: false))).run()
            await app.stop()
            guard case .bindFailed = first.reason else {
                Issue.record("reason \(first.reason)")
                return
            }
            #expect(first.placement == .restaged)
            #expect(FileSendEnding.next(for: first, left: false) == .retry(.device))
            expectKeptForTheSheet(f, job)
            #expect(f.appTakesOver(after: 60).takenOver.isEmpty)

            let second = await (try f.makeSend(job, keeping: Self.keeps(settingOn: false))).run()
            #expect(second.outcome == .sent)
            try await until("the receiver finished") { await f.incoming().first?.state == .finished }
            #expect(f.received() == ["photo.bin"])
            #expect(await f.incoming().count == 1)
        }
    }

    /// Cancel while connecting drops the share even when the sheet keeps shares: nothing staged,
    /// nothing for the app, nothing offered. (Cancel during the sheet's wait between attempts is
    /// `ShareModel`'s: it removes the staged job, as `cancel()` does before Send.)
    @Test func cancelWhileKeepingDropsTheShare() async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: false))
            send.cancel()
            let result = await send.run()
            #expect(result.outcome == .discarded)
            #expect(result.placement == .removed)
            #expect(FileSendEnding.next(for: result, left: false) == .ended)
            #expect(f.outbox.place(of: job.id) == nil)
            #expect(!FileManager.default.fileExists(atPath: f.outbox.jobURL(job.id, in: .staging).path))
            #expect(await f.incoming().isEmpty)
        }
    }

    /// A stalled pull is kept for the sheet and never offered again by itself: `next` is Try Again,
    /// and the receiver sees a second offer only once a new attempt is made (the user's tap).
    @Test func aStallThenTryAgainOffersAgainOnlyAfterTryAgain() async throws {
        try await withFixture(autoAccept: true) { f in
            let latch = Latch()
            await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
            let job = try f.stage([("video.mov", 40_000_000)])
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: false)) { $0.stall = .seconds(1) }
            let net = Task {
                try? await Task.sleep(for: .seconds(6))
                latch.open()
            }
            defer { net.cancel() }
            let result = await send.run()
            #expect(result.outcome == .reached(allWritten: false, stopped: false))
            #expect(result.reason == .stalled)
            #expect(result.placement == .restaged)
            #expect(result.job.reachedTransfer)
            #expect(FileSendEnding.next(for: result, left: false) == .tryAgain)
            expectKeptForTheSheet(f, job)
            expectLetGo(f)
            latch.open()
            await f.receiver.setAfterPieceForSheetTest {}
            // Nothing offered again by itself.
            try await Task.sleep(for: .seconds(2))
            #expect(await f.incoming().count == 1)

            // Try Again: a new attempt, under a new key: a second offer reaches the receiver, and
            // the receiver pulls it although its channel to the first session is dead
            // (`WarpSession.peerAskedForDuplex` replaces it).
            let again = try f.makeSend(job, keeping: Self.keeps(settingOn: false)) { $0.stall = .seconds(5) }
            let second = await again.run()
            let rows = await f.incoming()
            #expect(rows.count == 2)
            #expect(Set(rows.map(\.id)).count == 2)
            #expect(second.outcome == .sent)
            expectLetGo(f)
        }
    }

    /// "Send from Warp Transfer" while the device asks: the app has opened, so the sheet's keep rule
    /// says no (`ShareModel`'s `appChosen`), and the hand-off commits the share for the app once
    /// and withdraws the offer. net.wanted as the app comes up afterwards changes nothing.
    @Test func sendFromTheAppWhileWaitingHandsTheShareOverOnce() async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let chosen = ChosenFlag()
            let send = try f.makeSend(job, keeping: { _ in !chosen.isSet })
            let running = Task { await send.run { updates.add($0) } }
            try await until("waiting for Accept") { updates.sawWaiting }
            let row = try #require(await f.waitingRows().first)
            chosen.set()
            send.handOff(.continueInApp)
            send.handOff(.networkWanted)
            let result = await running.value
            #expect(result.outcome == .new)
            #expect(result.isForTheApp)
            #expect(FileSendEnding.next(for: result, left: false) == .ended)
            #expect(f.outbox.place(of: job.id) == .ready)
            #expect(f.outbox.jobs(in: .ready).jobs.count == 1)
            #expect(!FileManager.default.fileExists(atPath: f.outbox.jobURL(job.id, in: .staging).path))
            send.handOff(.continueInApp)
            #expect(f.outbox.jobs(in: .ready).jobs.count == 1)
            expectLetGo(f)
            try await until("the row withdrawn") { await f.incoming().first { $0.id == row.id }?.state == .cancelledBySender }
            #expect(f.received().isEmpty)
        }
    }

    /// The app comes up and asks for its ports (net.wanted) before the button's hand-off: the share
    /// is kept for the sheet (`next` is `.toApp`, which the sheet commits once); a late
    /// "Send from Warp Transfer" hand-off on the settled send changes nothing.
    @Test func netWantedBeforeTheButtonLeavesOneHandOff() async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: false))
            let running = Task { await send.run { updates.add($0) } }
            try await until("waiting for Accept") { updates.sawWaiting }
            send.handOff(.networkWanted)
            let result = await running.value
            #expect(result.placement == .restaged)
            #expect(FileSendEnding.next(for: result, left: false) == .toApp)
            send.handOff(.continueInApp)
            expectKeptForTheSheet(f, job)
            expectLetGo(f)
        }
    }

    /// Leaving with "Finish in Warp Transfer" off: the offer is withdrawn and the share kept for the
    /// sheet, which drops it; nothing is left in the outbox for the app (its sweep finds nothing).
    @Test(arguments: [FileSend.HandOff.hostLeft, .resignedActive])
    func leavingWithTheSettingOffLeavesNothingInTheOutbox(_ why: FileSend.HandOff) async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: false))
            let running = Task { await send.run { updates.add($0) } }
            try await until("waiting for Accept") { updates.sawWaiting }
            let row = try #require(await f.waitingRows().first)
            send.handOff(why)
            let result = await running.value
            #expect(result.outcome == .new)
            #expect(result.placement == .restaged)
            #expect(FileSendEnding.next(for: result, left: false) == .left)
            #expect(FileSendEnding.notice(for: result) == nil)
            // The sheet drops it (`ShareModel.settleLeftNow`).
            #expect(try f.outbox.remove(job.id, from: .staging))
            #expect(f.outbox.place(of: job.id) == nil)
            #expect(f.outbox.jobs(in: .ready).jobs.isEmpty)
            #expect(f.appTakesOver(after: 60).takenOver.isEmpty)
            expectLetGo(f)
            try await until("the row withdrawn") { await f.incoming().first { $0.id == row.id }?.state == .cancelledBySender }
            #expect(f.received().isEmpty)
        }
    }

    /// net.wanted while the sheet is still on screen (an iPad: the app brought to the front beside
    /// it) is not a leave: the offer is withdrawn and the share kept, and it goes to the app in
    /// front (`toApp`), never dropped, whatever the setting. Only with the host's own leave event
    /// (`left`) is it rule A.
    @Test(arguments: [false, true])
    func netWantedWithTheSheetOnScreenGoesToTheApp(settingOn: Bool) async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: settingOn))
            let running = Task { await send.run { updates.add($0) } }
            try await until("waiting for Accept") { updates.sawWaiting }
            send.handOff(.networkWanted)
            let result = await running.value
            #expect(result.outcome == .new)
            #expect(result.reason == .handOff(.networkWanted))
            #expect(result.placement == .restaged)
            #expect(!FileSendEnding.isLeave(result.reason))
            #expect(FileSendEnding.next(for: result, left: false) == .toApp)
            #expect(FileSendEnding.next(for: result, left: true) == .left)
            expectKeptForTheSheet(f, job)
            expectLetGo(f)
            try await until("the row withdrawn") { await f.incoming().first?.state == .cancelledBySender }
        }
    }

    /// Leaving with "Finish in Warp Transfer" on: today's hand-off, unchanged (new, no key, in ready/).
    @Test func leavingWithTheSettingOnHandsOffAsBefore() async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try f.stage()
            let updates = Updates()
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: true))
            let running = Task { await send.run { updates.add($0) } }
            try await until("waiting for Accept") { updates.sawWaiting }
            send.handOff(.hostLeft)
            let result = await running.value
            #expect(result.outcome == .new)
            #expect(result.placement == .handedOff)
            #expect(FileSendEnding.next(for: result, left: true) == .ended)
            #expect(FileSendEnding.notice(for: result) == .waiting)
            try expectHandedOffAsNew(f, job)
            expectLetGo(f)
        }
    }

    /// With the setting on, a share that fails while the sheet is still on screen is kept for the
    /// sheet all the same: the setting only changes what leaving does.
    @Test func theSettingOnlyChangesLeaving() {
        let keepOn = Self.keeps(settingOn: true)
        #expect(keepOn(.unreachable("x")))
        #expect(keepOn(.notOnline("x")))
        #expect(keepOn(.stalled))
        #expect(keepOn(.handOff(.addressChanged)))
        #expect(!keepOn(.handOff(.hostLeft)))
        #expect(!keepOn(.expired))
        let keepOff = Self.keeps(settingOn: false)
        #expect(keepOff(.handOff(.hostLeft)))
        #expect(keepOff(.expired))
    }
}

/// "Send from Warp Transfer" has opened the app (`ShareModel`'s `appChosen`).
private final class ChosenFlag: Sendable {
    private let flag = Atomic<Bool>(false)
    var isSet: Bool { flag.load(ordering: .relaxed) }
    func set() { flag.store(true, ordering: .relaxed) }
}
