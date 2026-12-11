// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization
import Testing
@testable import OutboxKit
@testable import SheetSend
@testable import WarpCore

/// A pull cut by the network is offered again from the sheet by itself, with only the top-level
/// items the receiver did not have complete, at most `FileSendEnding.maxAutoResends` times; an
/// address change that keeps the session's own address cuts nothing (owner, 2026-12-11).
extension SheetSendSuites.FileSendTests {
    /// Three items, the pull cut by the network after the first two went out: the share is kept,
    /// `next` resends it, and the resend offers only the third item, under a new key, once.
    /// Sent whole again instead (`resendAll`: a compressed share, a sender that does not know the
    /// receiver keeps them, a Retry), our receiver replaces the copies the cut kept: no "a (1).bin".
    @Test(arguments: [false, true])
    func aCutMultiItemShareResendsOnlyTheUnfinishedItemsOnce(resendAll: Bool) async throws {
        try await withFixture(autoAccept: true) { f in
            // During the first pull the receiver takes a piece every 300 ms, so that the sender's
            // window opens now and then and it reports progress; once it has reported a.bin and
            // b.bin out, the receiver holds until the cut, so that the pull cannot finish first,
            // however loaded the machine. No stall: only the network cuts this pull.
            let first = Mutex(true)
            let hold = Mutex(false)
            let latch = Latch(safetyNet: .seconds(40))
            await f.receiver.setAfterPieceForSheetTest {
                guard first.withLock({ $0 }) else { return }
                if hold.withLock({ $0 }) {
                    await latch.wait()
                } else {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            let job = try f.stage([("a.bin", 200_000), ("b.bin", 200_000), ("c.bin", 60_000_000)])
            guard case .files(let files) = job.payload else {
                Issue.record("no files")
                return
            }
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: false)) {
                $0.finishIfLeft = .zero
                $0.stall = .seconds(40)
            }
            let running = Task { await send.run() }
            try await until("pulling") { if case .pulling = send.stage { true } else { false } }
            let session = try #require(send.sessionForTest)
            try await until("a.bin and b.bin out", timeout: 30) {
                (await session.transfers().first?.bytesTransferred ?? 0) > 400_000
            }
            hold.withLock { $0 = true }
            // The phone's Wi-Fi address goes.
            await session.setCurrentAddressesForSheetTest { [IPAddress("10.9.8.7")!] }
            await session.restartIfAddressesChanged()
            let cut = await running.value
            first.withLock { $0 = false }
            latch.open()
            #expect(cut.outcome == .reached(allWritten: false, stopped: false))
            #expect(cut.reason == .handOff(.addressChanged))
            #expect(cut.placement == .restaged)
            #expect(cut.pulledBytes > 400_000)
            #expect(cut.pulledBytes < job.totalBytes)
            #expect(FileSendEnding.isNetworkCut(cut, networkWasDown: false))
            #expect(FileSendEnding.next(for: cut, left: false, networkCut: true, resends: 0) == .resend)
            expectKeptForTheSheet(f, job)
            expectLetGo(f)

            // What upstream keeps (a.bin and b.bin) is not offered again. No allowance for bytes
            // in flight here, to check the arithmetic; the sheet uses `inFlightAllowance`.
            let remaining = resendAll ? files
                : FileSendEnding.remainingFiles(files, pulledBytes: cut.pulledBytes, keepsCompleted: true, inFlight: 0)
            #expect(remaining.map(\.name) == (resendAll ? ["a.bin", "b.bin", "c.bin"] : ["c.bin"]))
            var again = job
            again.payload = .files(remaining)
            let second = await (try f.makeSend(again, keeping: Self.keeps(settingOn: false))).run()
            #expect(second.outcome == .sent)
            #expect(second.placement == .removed)
            try await until("the receiver finished") { await f.incoming().contains { $0.state == .finished } }
            // Our own receiver keeps the items of the cut pull it finished (`IncomingWriter.abort`),
            // as upstream does: a.bin and b.bin from the first pull, c.bin from the second.
            try await until("the cut's items kept") { f.received().count == 3 }
            #expect(f.received() == ["a.bin", "b.bin", "c.bin"])
            #expect(f.receivedIntact("a.bin") && f.receivedIntact("b.bin") && f.receivedIntact("c.bin"))
            // Offered twice in all, under two keys; the second with only the unfinished item.
            try await Task.sleep(for: .seconds(1))
            let rows = await f.incoming()
            #expect(rows.count == 2)
            #expect(Set(rows.map(\.id)).count == 2)
            #expect(rows.first { $0.state == .finished }?.topLevelNames == remaining.map(\.name))
            #expect(f.outbox.place(of: job.id) == nil)
            expectLetGo(f)
        }
    }

    /// An address change that keeps the session's own address to the receiver (cellular, an IPv6
    /// temporary address) does not cut a pull: it finishes.
    @Test func anUnrelatedAddressChangeDoesNotCutAPull() async throws {
        try await withFixture(autoAccept: true) { f in
            let latch = Latch()
            await f.receiver.setAfterPieceForSheetTest { await latch.wait() }
            let job = try f.stage([("video.mov", 20_000_000)])
            let send = try f.makeSend(job, keeping: Self.keeps(settingOn: false)) { $0.finishIfLeft = .zero }
            let running = Task { await send.run() }
            try await until("pulling") { if case .pulling = send.stage { true } else { false } }
            let session = try #require(send.sessionForTest)
            await session.setCurrentAddressesForSheetTest {
                [IPAddress("127.0.0.1")!, IPAddress("10.168.99.71")!, IPAddress("2a02:2378:1000::1")!]
            }
            await session.restartIfAddressesChanged()
            try await Task.sleep(for: .seconds(1))
            guard case .pulling = send.stage else {
                Issue.record("cut by an unrelated change: \(send.stage)")
                latch.open()
                _ = await running.value
                return
            }
            latch.open()
            let result = await running.value
            #expect(result.outcome == .sent)
            #expect(result.placement == .removed)
            try await until("the receiver finished") { await f.incoming().first?.state == .finished }
            #expect(f.receivedIntact("video.mov"))
            #expect(await f.incoming().count == 1)
            expectLetGo(f)
        }
    }
}

extension SheetSendSuites.EndingTests {
    static let three = [OutboxJob.File(name: "a.jpg", bytes: 100), OutboxJob.File(name: "folder", bytes: 300),
                        OutboxJob.File(name: "c.mov", bytes: 1_000)]

    func cut(_ reason: FileSend.Reason, allWritten: Bool = false, stopped: Bool = false,
             outcome: FileSendGate.Outcome? = nil) -> FileSend.Result {
        FileSend.Result(outcome: outcome ?? .reached(allWritten: allWritten, stopped: stopped), placement: .restaged,
                        reason: reason, job: Self.job, offered: true, pulledBytes: 500)
    }

    /// Only items every byte of which, plus what may be in flight, plus a byte of what follows,
    /// went out count as complete: upstream removes the item its last piece named.
    @Test func remainingFilesSkipsOnlyCompletedTopLevelItems() {
        let names = { (files: [OutboxJob.File]) in files.map(\.name) }
        func left(_ pulled: UInt64, inFlight: UInt64 = 0, keeps: Bool = true, compressed: Bool = false) -> [String] {
            names(FileSendEnding.remainingFiles(Self.three, pulledBytes: pulled, keepsCompleted: keeps,
                                                compressed: compressed, inFlight: inFlight))
        }
        #expect(left(0) == ["a.jpg", "folder", "c.mov"])
        // a.jpg's last byte went out, nothing after it: upstream may still name it current.
        #expect(left(100) == ["a.jpg", "folder", "c.mov"])
        #expect(left(101) == ["folder", "c.mov"])
        // The folder counts only once everything in it went out.
        #expect(left(400) == ["folder", "c.mov"])
        #expect(left(401) == ["c.mov"])
        // What may still be in flight keeps an item that went out last in the list.
        #expect(left(401, inFlight: 50) == ["folder", "c.mov"])
        #expect(left(451, inFlight: 50) == ["c.mov"])
        // The last item never counts as complete: the receiver may still be writing it.
        #expect(left(1_400) == ["c.mov"])
        // The default allowance for bytes in flight (32 MiB) is far more than these items.
        #expect(names(FileSendEnding.remainingFiles(Self.three, pulledBytes: 1_400, keepsCompleted: true))
                == ["a.jpg", "folder", "c.mov"])
        // A receiver that keeps nothing of a cut transfer (our apps) gets everything again.
        #expect(left(1_400, keeps: false) == ["a.jpg", "folder", "c.mov"])
        // With zlib offered, bytes counted before compression say nothing about what is in
        // flight on the wire: every item again (upstream replaces, so no second copy).
        #expect(left(1_400, compressed: true) == ["a.jpg", "folder", "c.mov"])
        #expect(left(101, compressed: true) == ["a.jpg", "folder", "c.mov"])
    }

    /// Only a receiver that states a non-Apple device type keeps its finished items; one of ours,
    /// or one whose kind is unknown (it may be ours), gets every item again.
    @Test func onlyStatedNonAppleReceiversKeepFinishedItems() {
        for ours in ["MacBook", "iMac", "Mac mini", "Mac Studio", "Mac Pro", "Mac", "iPhone", "iPad", "", nil]
            as [String?] {
            #expect(!FileSendEnding.receiverKeepsCompletedItems(kind: ours), "\(String(describing: ours))")
        }
        for other in ["Linux", "Windows", "Android"] {
            #expect(FileSendEnding.receiverKeepsCompletedItems(kind: other), "\(other)")
        }
    }

    /// A receiver that says it keeps finished items (TXT `keeps-finished`: our apps since they
    /// do) gets only the unfinished items again, whatever its kind; one that says nothing keeps
    /// the rule above.
    @Test func receiversThatSayTheyKeepGetOnlyTheRest() {
        for kind in ["iPhone", "iPad", "MacBook", "", nil] as [String?] {
            #expect(FileSendEnding.receiverKeepsCompletedItems(kind: kind, keepsFinished: true))
            #expect(!FileSendEnding.receiverKeepsCompletedItems(kind: kind, keepsFinished: false))
        }
        let peer = PeerEntry(id: "phone", title: "phone", hostname: "iOS-device", kind: "iPhone",
                             keepsFinishedItems: true)
        let keeps = FileSendEnding.receiverKeepsCompletedItems(kind: peer.kind,
                                                               keepsFinished: peer.keepsFinishedItems == true)
        #expect(FileSendEnding.remainingFiles(Self.three, pulledBytes: 401, keepsCompleted: keeps, inFlight: 0)
                .map(\.name) == ["c.mov"])
        let older = PeerEntry(id: "phone", title: "phone", hostname: "iOS-device", kind: "iPhone")
        let olderKeeps = FileSendEnding.receiverKeepsCompletedItems(kind: older.kind,
                                                                    keepsFinished: older.keepsFinishedItems == true)
        #expect(FileSendEnding.remainingFiles(Self.three, pulledBytes: 401, keepsCompleted: olderKeeps, inFlight: 0)
                .map(\.name) == ["a.jpg", "folder", "c.mov"])
    }

    /// A cut by the network is resent by itself three times; the fourth asks for Try Again.
    @Test func automaticResendsStopAtTheCap() {
        let result = cut(.handOff(.addressChanged))
        #expect(FileSendEnding.isNetworkCut(result, networkWasDown: false))
        for resends in 0..<FileSendEnding.maxAutoResends {
            #expect(FileSendEnding.next(for: result, left: false, networkCut: true, resends: resends) == .resend)
        }
        #expect(FileSendEnding.maxAutoResends == 3)
        #expect(FileSendEnding.next(for: result, left: false, networkCut: true, resends: 3) == .tryAgain)
        #expect(FileSendEnding.next(for: result, left: false, networkCut: false, resends: 0) == .tryAgain)
    }

    /// Never on the host leaving, a decline, a stop by the user or the receiver, a receiver's own
    /// error, or a pull every piece of which went out; a stall or failure only with the network down.
    @Test func noResendAfterLeavingDeclineOrAStop() {
        let left = cut(.handOff(.hostLeft))
        #expect(!FileSendEnding.isNetworkCut(left, networkWasDown: true))
        #expect(FileSendEnding.next(for: left, left: false, networkCut: true) == .left)
        #expect(FileSendEnding.next(for: cut(.handOff(.addressChanged)), left: true, networkCut: true) == .left)

        let declined = cut(.declined, outcome: .declined)
        #expect(!FileSendEnding.isNetworkCut(declined, networkWasDown: true))
        #expect(FileSendEnding.next(for: declined, left: false, networkCut: true) == .ended)

        #expect(!FileSendEnding.isNetworkCut(cut(.stopped, stopped: true), networkWasDown: true))
        #expect(!FileSendEnding.isNetworkCut(cut(.pullFailed(FileSend.receiverStopped)), networkWasDown: true))
        #expect(!FileSendEnding.isNetworkCut(cut(.handOff(.addressChanged), allWritten: true), networkWasDown: true))
        #expect(!FileSendEnding.isNetworkCut(cut(.pullFailed("disk full")), networkWasDown: false))
        #expect(FileSendEnding.isNetworkCut(cut(.pullFailed("connection reset")), networkWasDown: true))
        #expect(!FileSendEnding.isNetworkCut(cut(.stalled), networkWasDown: false))
        #expect(FileSendEnding.isNetworkCut(cut(.stalled), networkWasDown: true))
    }

    /// Up while Wi-Fi or wired Ethernet is; "was down" until `networkCutWindow` after it is back.
    @Test func theLocalNetworkIsWiFiOrWired() {
        let watch = LocalNetworkWatch()
        // Down until it is known: nothing is dialled before the first answer.
        #expect(!watch.isUp)
        let t0 = ContinuousClock.now
        watch.record(.wifi, satisfied: false, at: t0)
        watch.record(.wired, satisfied: false, at: t0)
        #expect(!watch.isUp)
        #expect(watch.wasDown(within: FileSendEnding.networkCutWindow, now: t0))
        watch.record(.wifi, satisfied: true, at: t0 + .seconds(15))
        #expect(watch.isUp)
        #expect(watch.wasDown(within: FileSendEnding.networkCutWindow, now: t0 + .seconds(24)))
        #expect(!watch.wasDown(within: FileSendEnding.networkCutWindow, now: t0 + .seconds(26)))
        watch.record(.wifi, satisfied: false, at: t0 + .seconds(30))
        watch.record(.wired, satisfied: true, at: t0 + .seconds(31))
        #expect(watch.isUp)
    }

    /// The first attempt waits for the first answer; an answer of "up" is not a return after a drop.
    @Test func theFirstAnswerIsAwaitedAndIsNotAReturn() async {
        let watch = LocalNetworkWatch()
        let begun = ContinuousClock.now
        await watch.firstAnswer(within: .milliseconds(200))
        #expect(ContinuousClock.now - begun >= .milliseconds(200))   // no answer: waited it out
        #expect(!watch.isUp)
        let t0 = ContinuousClock.now
        watch.record(.wifi, satisfied: true, at: t0)
        let answered = ContinuousClock.now
        await watch.firstAnswer(within: .seconds(30))
        #expect(ContinuousClock.now - answered < .seconds(5))
        #expect(watch.isUp)
        #expect(!watch.wasDown(within: FileSendEnding.networkCutWindow, now: t0))

        // Wi-Fi off from the start: known down once both have answered.
        let off = LocalNetworkWatch()
        off.record(.wifi, satisfied: false)
        off.record(.wired, satisfied: false)
        let asked = ContinuousClock.now
        await off.firstAnswer(within: .seconds(30))
        #expect(ContinuousClock.now - asked < .seconds(5))
        #expect(!off.isUp)
    }
}
