// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

/// The app's side of the port lock: the wait before a start, the retries after a failed one
/// (P2), and the ConnectID it keeps meanwhile (P4).
@Suite struct AppStartGateTests {
    let boot = "BOOT-A"

    func lease(at date: Date = t0, stage: SheetLease.Stage = .pulling, bytes: UInt64 = 0, total: UInt64 = 0,
               boot: String? = nil, job: UUID = UUID()) -> SheetLease {
        SheetLease(job: job, stage: stage, bytes: bytes, total: total, renewedAt: date, boot: boot ?? self.boot, pid: 100)
    }

    // MARK: Before a start

    @Test func withoutALiveLeaseItStartsAtOnce() {
        var gate = AppStartGate()
        #expect(gate.beforeStart(lease: nil, now: t0, currentBoot: boot) == .start)
        #expect(gate.beforeStart(lease: lease(at: t0 - 6), now: t0, currentBoot: boot) == .start)        // stale
        #expect(gate.beforeStart(lease: lease(boot: "BOOT-B"), now: t0, currentBoot: boot) == .start)   // another boot
        #expect(gate.beforeStart(lease: lease(stage: .released), now: t0, currentBoot: boot) == .start)
        #expect(gate == AppStartGate())   // nothing to remember
    }

    @Test func aLiveLeaseIsWaitedOnForSixtySecondsAtMost() {
        var gate = AppStartGate()
        let first = lease(at: t0, stage: .waiting)
        #expect(gate.beforeStart(lease: first, now: t0, currentBoot: boot) == .wait(first))
        let renewed = lease(at: t0 + 30, bytes: 10, total: 100)
        #expect(gate.beforeStart(lease: renewed, now: t0 + 30.5, currentBoot: boot) == .wait(renewed))
        let last = lease(at: t0 + 59)
        #expect(gate.beforeStart(lease: last, now: t0 + 59.9, currentBoot: boot) == .wait(last))
        let still = lease(at: t0 + 60)
        #expect(gate.beforeStart(lease: still, now: t0 + 60, currentBoot: boot) == .startAnyway(still))
        #expect(gate.waitingSince == t0)
    }

    /// The 60 s are for the episode: a retry after the wait does not wait as long again.
    @Test func theWaitIsBoundedAcrossAnEpisode() {
        var gate = AppStartGate()
        _ = gate.beforeStart(lease: lease(at: t0), now: t0, currentBoot: boot)
        #expect(gate.beforeStart(lease: lease(at: t0 + 20, stage: .released), now: t0 + 20, currentBoot: boot) == .start)
        let again = lease(at: t0 + 61)
        #expect(gate.beforeStart(lease: again, now: t0 + 61, currentBoot: boot) == .startAnyway(again))
        // A new episode waits again.
        gate.reset()
        let fresh = lease(at: t0 + 61)
        #expect(gate.beforeStart(lease: fresh, now: t0 + 61, currentBoot: boot) == .wait(fresh))
    }

    @Test func aClockSetBackEndsTheWait() {
        var gate = AppStartGate()
        _ = gate.beforeStart(lease: lease(at: t0), now: t0, currentBoot: boot)
        // The sheet renews by the new clock, an hour behind: the wait does not last an hour more.
        let behind = lease(at: t0 - 3600)
        #expect(gate.beforeStart(lease: behind, now: t0 - 3600, currentBoot: boot) == .startAnyway(behind))
    }

    // MARK: net.wanted

    /// One post can go unheard (a sheet that registers after it, a coalesced post): the app asks
    /// again every second for as long as it waits, then at the start it makes anyway, and before
    /// each retry while the lease is still live.
    @Test func netWantedIsPostedAgainEverySecondWhileTheLeaseStaysLive() {
        var gate = AppStartGate()
        let job = UUID()
        var asked: [TimeInterval] = []
        // Quarter seconds, exact in binary: the poll every 250 ms.
        var elapsed: TimeInterval = 0
        var startedAnyway = false
        while !startedAnyway {
            let now = t0 + elapsed
            // Renewed every 2 s, as the sheet does.
            let held = lease(at: t0 + (elapsed / 2).rounded(.down) * 2, job: job)
            switch gate.beforeStart(lease: held, now: now, currentBoot: boot) {
            case .wait(let live):
                if gate.asksForNetwork(lease: live, now: now) { asked.append(elapsed) }
                elapsed += 0.25
            case .startAnyway(let live):
                if gate.asksForNetwork(lease: live, now: now) { asked.append(elapsed) }
                startedAnyway = true
            case .start:
                Issue.record("the lease is live throughout")
                return
            }
        }
        #expect(elapsed == 60)
        // At once, then each second, the start made anyway at 60 s included.
        #expect(asked == (0...60).map(TimeInterval.init))
        #expect(gate.askedAt == t0 + 60)
        // The retries come 2 s and more apart: each one asks again.
        let atRetry = lease(at: t0 + 62, job: job)
        guard case .startAnyway(let live) = gate.beforeStart(lease: atRetry, now: t0 + 62, currentBoot: boot) else {
            Issue.record("still live at the retry")
            return
        }
        let askedAtRetry = gate.asksForNetwork(lease: live, now: t0 + 62)
        #expect(askedAtRetry)
    }

    @Test func anotherSheetIsAskedAtOnce() {
        var gate = AppStartGate()
        // `#expect` cannot call a mutating method itself.
        func asks(_ lease: SheetLease, at now: Date) -> Bool { gate.asksForNetwork(lease: lease, now: now) }
        let first = lease(at: t0)
        #expect(asks(first, at: t0))
        #expect(!asks(first, at: t0 + 0.25))
        // The same sheet, renewed and further on: the same holder.
        #expect(!asks(lease(at: t0 + 1, stage: .waiting, job: first.job), at: t0 + 0.75))
        // Another job, or the same job in another process: asked at once.
        let other = lease(at: t0)
        #expect(asks(other, at: t0 + 0.5))
        var otherPid = other
        otherPid.pid = 101
        #expect(asks(otherPid, at: t0 + 0.75))
        #expect(!asks(otherPid, at: t0 + 1.5))
        #expect(asks(otherPid, at: t0 + 1.75))
        // A clock set back asks again rather than going quiet.
        #expect(asks(otherPid, at: t0 - 3600))
        // A new episode asks at once.
        gate.reset()
        #expect(gate.askedAt == nil)
        #expect(asks(otherPid, at: t0 - 3600))
    }

    // MARK: After a failed start

    @Test func retriesDoubleUntilSixtySecondsAfterTheFirstFailure() {
        var gate = AppStartGate()
        let released = lease(at: t0, stage: .released)
        var now = t0
        var delays: [Duration] = []
        while case .retry(let delay) = gate.startFailed(lease: released, inFront: true, now: now, currentBoot: boot) {
            delays.append(delay)
            now += delay.timeInterval
        }
        // The last one is cut to the window, so the last try comes at 60 s.
        #expect(delays == [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)])
        #expect(now == t0 + 60)
        #expect(gate == AppStartGate())   // gave up: the episode is over
    }

    @Test func aLiveLeaseIsRecent() {
        var gate = AppStartGate()
        #expect(gate.startFailed(lease: lease(at: t0), inFront: true, now: t0, currentBoot: boot)
            == .retry(after: .seconds(2)))
        #expect(gate.failingSince == t0 && gate.retries == 1)
    }

    @Test func withoutARecentLeaseItGivesUpAtOnce() {
        var gate = AppStartGate()
        #expect(gate.startFailed(lease: nil, inFront: true, now: t0, currentBoot: boot) == .giveUp)
        #expect(gate.startFailed(lease: lease(at: t0 - 120, stage: .released), inFront: true, now: t0,
                                 currentBoot: boot) == .giveUp)
        #expect(gate.startFailed(lease: lease(at: t0, boot: "BOOT-B"), inFront: true, now: t0, currentBoot: boot)
            == .giveUp)
        #expect(gate.startFailed(lease: lease(at: t0 - 119, stage: .released), inFront: true, now: t0,
                                 currentBoot: boot) == .retry(after: .seconds(2)))
    }

    /// Out of the front the next foreground's resume is the retry; back in front, a failure
    /// starts a new series.
    @Test func outOfTheFrontItGivesUp() {
        var gate = AppStartGate()
        let recent = lease(at: t0, stage: .released)
        _ = gate.beforeStart(lease: lease(at: t0 - 1), now: t0 - 1, currentBoot: boot)
        #expect(gate.startFailed(lease: recent, inFront: true, now: t0, currentBoot: boot) == .retry(after: .seconds(2)))
        #expect(gate.startFailed(lease: recent, inFront: false, now: t0 + 2, currentBoot: boot) == .giveUp)
        #expect(gate == AppStartGate())
        #expect(gate.startFailed(lease: recent, inFront: true, now: t0 + 30, currentBoot: boot)
            == .retry(after: .seconds(2)))
        #expect(gate.failingSince == t0 + 30)
    }

    // MARK: The status line

    @Test func theFinishingLine() {
        func line(_ stage: SheetLease.Stage, _ bytes: UInt64, _ total: UInt64) -> String {
            AppStartGate.finishingLine(lease(stage: stage, bytes: bytes, total: total))
        }
        #expect(line(.pulling, 62, 100) == "Finishing a share from the share sheet… 62%")
        #expect(line(.pulling, 29, 100) == "Finishing a share from the share sheet… 29%")
        #expect(line(.pulling, 999, 1000) == "Finishing a share from the share sheet… 99%")
        #expect(line(.settling, 100, 100) == "Finishing a share from the share sheet… 100%")
        #expect(line(.pulling, 200, 100) == "Finishing a share from the share sheet… 100%")
        #expect(line(.pulling, .max / 2, .max) == "Finishing a share from the share sheet… 49%")
        // No total yet, or not pulling: the bytes say nothing.
        #expect(line(.pulling, 0, 0) == "Finishing a share from the share sheet…")
        #expect(line(.waiting, 0, 100) == "Finishing a share from the share sheet…")
        #expect(line(.connecting, 0, 100) == "Finishing a share from the share sheet…")
    }

    // MARK: The lease, as the app reads it

    @Test func recentByTimeAndBoot() {
        let held = lease(at: t0)
        #expect(held.isRecent(now: t0 + 119.9, boot: boot))
        #expect(!held.isRecent(now: t0 + 120, boot: boot))
        #expect(held.isRecent(now: t0 - 119.9, boot: boot))   // a clock set back
        #expect(!held.isRecent(now: t0 - 120, boot: boot))
        #expect(lease(at: t0, stage: .released).isRecent(now: t0 + 60, boot: boot))
        #expect(!held.isRecent(now: t0, boot: "BOOT-B"))
        #expect(held.isRecent(now: t0, boot: nil))
        #expect(held.isLive(now: t0 + 5.9, boot: boot) && held.isRecent(now: t0 + 5.9, boot: boot))
    }

    @Test func theProgressOfOneJob() {
        let job = UUID()
        let pulling = lease(stage: .pulling, bytes: 25, total: 100, job: job)
        #expect(pulling.progress(of: job, now: t0, boot: boot) == SheetProgress(stage: .pulling, fraction: 0.25))
        #expect(pulling.progress(of: UUID(), now: t0, boot: boot) == nil)   // another job's lease
        #expect(pulling.progress(of: job, now: t0 + 6, boot: boot) == nil)   // stale
        #expect(pulling.progress(of: job, now: t0, boot: "BOOT-B") == nil)
        #expect(lease(stage: .released, job: job).progress(of: job, now: t0, boot: boot) == nil)
        #expect(lease(stage: .waiting, total: 100, job: job).progress(of: job, now: t0, boot: boot)
            == SheetProgress(stage: .waiting, fraction: nil))
        #expect(lease(stage: .settling, bytes: 100, total: 100, job: job).progress(of: job, now: t0, boot: boot)
            == SheetProgress(stage: .settling, fraction: 1))
    }

    // MARK: ConnectID (P4)

    @Test func theConnectIDStaysWhileASheetMayRunUnderIt() {
        func mayReplace(_ stored: String?, _ lease: SheetLease?, now: Date = t0) -> Bool {
            ConnectIDPolicy.mayReplace(stored: stored, with: "IPHONE-NEW", lease: lease, now: now, currentBoot: boot)
        }
        #expect(mayReplace(nil, lease(at: t0)))                 // the first one replaces nothing
        #expect(ConnectIDPolicy.mayReplace(stored: "IPHONE-NEW", with: "IPHONE-NEW", lease: lease(at: t0), now: t0,
                                           currentBoot: boot))
        #expect(mayReplace("IPHONE-OLD", nil))
        #expect(!mayReplace("IPHONE-OLD", lease(at: t0)))        // a sheet runs under it
        #expect(!mayReplace("IPHONE-OLD", lease(at: t0 - 119, stage: .released)))
        #expect(mayReplace("IPHONE-OLD", lease(at: t0 - 120, stage: .released)))
        #expect(mayReplace("IPHONE-OLD", lease(at: t0, boot: "BOOT-B")))
    }

    /// Through the file, as the app's store reads it: a corrupt lease holds nothing.
    @Test func theConnectIDThroughTheLeaseFile() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        let mine = SheetLease(job: UUID(), renewedAt: t0, boot: boot, pid: 7)
        #expect(try file.acquire(mine, now: t0) == .acquired)
        try file.release(mine, now: t0 + 10)
        #expect(!ConnectIDPolicy.mayReplace(stored: "A", with: "B", lease: file.read(), now: t0 + 129, currentBoot: boot))
        #expect(ConnectIDPolicy.mayReplace(stored: "A", with: "B", lease: file.read(), now: t0 + 130, currentBoot: boot))
        try Data("{".utf8).write(to: file.url)
        #expect(ConnectIDPolicy.mayReplace(stored: "A", with: "B", lease: file.read(), now: t0, currentBoot: boot))
    }
}
