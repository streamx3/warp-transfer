// SPDX-License-Identifier: MPL-2.0

import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OutboxKit

/// sheet/: hold, hand-off, takeover and the strict write.
@Suite struct SheetFolderTests {
    @Test func holdIsOneRenameWithCommitsChecks() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        // Incomplete: an item listed but not there.
        let id = UUID()
        try outbox.stage(id)
        try outbox.writeJob(filesJob(id, [.init(name: "missing", bytes: 1)]), in: .staging)
        #expect(throws: OutboxError.incomplete(id, "missing item \"missing\"")) { try outbox.hold(id) }
        #expect(entries(outbox.url(of: .sheet)).isEmpty)

        let job = try stageComplete(outbox)
        let before = try #require(inode(outbox.jobURL(job.id, in: .staging)))
        try outbox.hold(job.id)
        #expect(inode(outbox.jobURL(job.id, in: .sheet)) == before)
        #expect(outbox.jobs(in: .sheet).jobs == [job])
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
        #expect(outbox.pendingSummary() == .init(count: 1, bytes: 5))
        // Gone from staging: the staging activity's expiry no longer interrupts it.
        #expect(try outbox.markInterrupted(job.id) == false)
        #expect(throws: OutboxError.notFound(job.id)) { try outbox.hold(job.id) }
    }

    /// The sheet keeps a share it could not send (2026-12-10): back to staging/, never to ready/,
    /// and held again for the next attempt. Gone (taken over) says false.
    @Test func unholdPutsTheJobBackInStaging() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox)
        try outbox.hold(job.id)
        #expect(try outbox.unhold(job.id))
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
        #expect(try outbox.readJob(job.id, in: .staging) == job)
        try outbox.hold(job.id)
        #expect(outbox.jobs(in: .sheet).jobs == [job])
        try outbox.handOff(job.id)
        #expect(try outbox.unhold(job.id) == false)
    }

    @Test func holdOfAnInterruptedJobSaysSo() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox)
        try outbox.markInterrupted(job.id)
        #expect(throws: OutboxError.interrupted(job.id)) { try outbox.hold(job.id) }
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
    }

    /// The staging activity's expiry against the hold: exactly one wins, and each wins some rounds.
    @Test func holdAndInterruptHaveExactlyOneWinner() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let rounds = 300
        let jobs = try (0..<rounds).map { _ in try stageComplete(outbox) }
        let spare = try Outbox(root: temp.path("spare"))
        let spread = try medianTime { try spare.hold(stageComplete(spare).id) } * 2
        let held = Mutex([Bool](repeating: false, count: rounds))
        let interrupted = Mutex([Bool](repeating: false, count: rounds))
        let failures = Mutex<[String]>([])
        race(rounds: rounds, spread: spread, { round in
            do {
                try outbox.hold(jobs[round].id)
                held.withLock { $0[round] = true }
            } catch OutboxError.interrupted(jobs[round].id) {
                // The hold lost, and says why.
            } catch {
                failures.withLock { $0.append(String(describing: error)) }
            }
        }, { round in
            do {
                let won = try outbox.markInterrupted(jobs[round].id)
                interrupted.withLock { $0[round] = won }
            } catch {
                failures.withLock { $0.append(String(describing: error)) }
            }
        })
        #expect(failures.withLock { $0 }.isEmpty)
        let didHold = held.withLock { $0 }
        let didInterrupt = interrupted.withLock { $0 }
        for (round, job) in jobs.enumerated() {
            #expect(didHold[round] != didInterrupt[round], "round \(round)")
            #expect((inode(outbox.jobURL(job.id, in: .sheet)) != nil) == didHold[round])
            #expect((inode(outbox.interruptedURL(job.id)) != nil) == didInterrupt[round])
        }
        let holds = didHold.filter { $0 }.count
        #expect(holds > 0 && holds < rounds, "held \(holds) of \(rounds)")
    }

    @Test func handOffMovesToReady() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        var job = try heldJob(outbox)
        job.lastKnownState = .new
        try outbox.writeJob(job, in: .sheet)
        #expect(try outbox.handOff(job.id))
        #expect(outbox.jobs(in: .ready).jobs == [job])
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
        // Again, or for a job the app took over: gone, nothing more to do.
        #expect(try outbox.handOff(job.id) == false)
        #expect(try outbox.takeOver(job.id) == false)
    }

    /// The sheet's hand-off against the app's takeover: one RENAME_EXCL each of the same folder,
    /// so exactly one wins, and each wins some rounds.
    @Test func handOffAndTakeOverHaveExactlyOneWinner() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let rounds = 300
        let jobs = try (0..<rounds).map { _ in try heldJob(outbox) }
        let spare = try Outbox(root: temp.path("spare"))
        let spread = try medianTime { try spare.handOff(heldJob(spare).id) } * 2
        let handedOff = Mutex([Bool](repeating: false, count: rounds))
        let takenOver = Mutex([Bool](repeating: false, count: rounds))
        let failures = Mutex<[String]>([])
        race(rounds: rounds, spread: spread, { round in
            do {
                let won = try outbox.handOff(jobs[round].id)
                handedOff.withLock { $0[round] = won }
            } catch {
                failures.withLock { $0.append(String(describing: error)) }
            }
        }, { round in
            do {
                let won = try outbox.takeOver(jobs[round].id)
                takenOver.withLock { $0[round] = won }
            } catch {
                failures.withLock { $0.append(String(describing: error)) }
            }
        })
        #expect(failures.withLock { $0 }.isEmpty)
        let sheet = handedOff.withLock { $0 }
        let app = takenOver.withLock { $0 }
        for (round, job) in jobs.enumerated() {
            #expect(sheet[round] != app[round], "round \(round)")
            #expect((inode(outbox.jobURL(job.id, in: .ready)) != nil) == sheet[round])
            #expect((inode(outbox.takeoverURL(job.id)) != nil) == app[round])
        }
        let sheetWins = sheet.filter { $0 }.count
        #expect(sheetWins > 0 && sheetWins < rounds, "the sheet won \(sheetWins) of \(rounds)")
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
    }

    @Test func removeFromSheet() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try heldJob(outbox)
        #expect(try outbox.remove(job.id, from: .sheet))
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
        #expect(entries(outbox.directory.appending(path: "trash")).isEmpty)
        #expect(try outbox.remove(job.id, from: .sheet) == false)
    }

    @Test func theLaunchSweepLeavesSheetAndTakeoverAlone() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try heldJob(outbox)
        let taken = try heldJob(outbox)
        #expect(try outbox.takeOver(taken.id))
        let report = outbox.sweepAtLaunch(now: .now + 30 * 24 * 3600)
        #expect(report == .init())
        #expect(outbox.jobs(in: .sheet).jobs == [job])
        #expect(outbox.requeueOrphans() == .init())
        #expect(outbox.removeAbandonedStaging(now: .now + 30 * 24 * 3600) == 0)
        #expect(outbox.jobs(in: .sheet).jobs == [job])
        #expect(outbox.jobs(at: outbox.takeoverDirectory).jobs == [taken])
    }

    /// Jobs move on between the folder reads, at each point between two of them: a hand-off
    /// (sheet/ to ready/) and the end of a takeover (takeover/ to ready/). Each is counted once.
    @Test(arguments: 1...4) func pendingSummaryCountsAMovingJobOnce(hook: Int) throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let handedOff = try heldJob(outbox, names: ["abc"])
        let taken = try heldJob(outbox, names: ["de"])
        #expect(try outbox.takeOver(taken.id))
        var pass = 0
        let summary = outbox.pendingSummary {
            pass += 1
            guard pass == hook else { return }
            _ = try? outbox.handOff(handedOff.id)
            outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false }, currentBoot: nil)
        }
        #expect(summary == .init(count: 2, bytes: 5))
        #expect(Set(outbox.jobs(in: .ready).jobs.map(\.id)) == [handedOff.id, taken.id])
    }

    @Test func pendingSummarySkipsFinishedSheetJobs() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        _ = try heldJob(outbox, names: ["abc"])
        var finished = try heldJob(outbox, names: ["x"])
        finished.lastKnownState = .finished
        try outbox.writeJob(finished, in: .sheet)
        #expect(outbox.pendingSummary() == .init(count: 1, bytes: 3))
    }

    // MARK: K2, the strict write

    @Test func theStrictWriteReplacesJobJSONAndLeavesNoTemporary() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        var job = try heldJob(outbox)
        let folder = outbox.jobURL(job.id, in: .sheet)
        let before = entries(folder)
        job.lastKnownState = .waiting
        job.offer = .init(key: 7, boot: "b")
        try outbox.writeJob(job, in: .sheet)
        #expect(try outbox.readJob(job.id, in: .sheet) == job)
        #expect(entries(folder) == before)
        #expect(sheetTemporaries(outbox).isEmpty)
    }

    @Test func theStrictWriteFailsOnceTheFolderHasMoved() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        var job = try heldJob(outbox)
        #expect(try outbox.takeOver(job.id))
        let taken = outbox.takeoverURL(job.id)
        let before = entries(taken)
        let jobFile = try Data(contentsOf: taken.appending(path: Outbox.jobFileName))

        job.lastKnownState = .transferring
        job.reachedTransfer = true
        #expect(throws: OutboxError.movedAway(job.id)) { try outbox.writeJob(job, in: .sheet) }

        // Nothing is left in the moved folder, and nothing at the top of sheet/.
        #expect(entries(taken) == before)
        #expect(try Data(contentsOf: taken.appending(path: Outbox.jobFileName)) == jobFile)
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
        // The same after a removal, and for a job never held.
        let removed = try heldJob(outbox)
        try outbox.remove(removed.id, from: .sheet)
        #expect(throws: OutboxError.movedAway(removed.id)) { try outbox.writeJob(removed, in: .sheet) }
        let never = filesJob()
        #expect(throws: OutboxError.movedAway(never.id)) { try outbox.writeJob(never, in: .sheet) }
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
    }

    /// The rename returned, but the folder moved before the write could check it: the rename may
    /// have landed after the app read job.json, so the write counts as failed.
    @Test func aRenameFollowedByAMoveCountsAsFailed() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        var job = try heldJob(outbox)
        job.lastKnownState = .transferring
        job.reachedTransfer = true
        #expect(throws: OutboxError.movedAway(job.id)) {
            try outbox.writeSheetJob(job, afterRename: { _ = try? outbox.takeOver(job.id) })
        }
        #expect(sheetTemporaries(outbox).isEmpty)
        // Still in place after the rename: success.
        var other = try heldJob(outbox)
        other.lastKnownState = .waiting
        try outbox.writeSheetJob(other, afterRename: {})
        #expect(try outbox.readJob(other.id, in: .sheet) == other)
    }

    /// A strict write against the app's move: whenever the write succeeds, the app's read right
    /// after its move sees it. Each side wins some rounds; nothing but job.json changes.
    @Test func aSuccessfulWriteIsAlwaysSeenAfterTheMove() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let rounds = 200
        let jobs = try (0..<rounds).map { _ in try heldJob(outbox) }
        let before = entries(outbox.jobURL(jobs[0].id, in: .sheet))
        let spare = try Outbox(root: temp.path("spare"))
        let spread = try medianTime {
            var job = try heldJob(spare)
            job.reachedTransfer = true
            try spare.writeJob(job, in: .sheet)
        } * 2
        let wrote = Mutex([Bool](repeating: false, count: rounds))
        let sawPull = Mutex([Bool?](repeating: nil, count: rounds))
        let failures = Mutex<[String]>([])
        race(rounds: rounds, spread: spread, { round in
            var pulled = jobs[round]
            pulled.lastKnownState = .transferring
            pulled.reachedTransfer = true
            do {
                try outbox.writeJob(pulled, in: .sheet)
                wrote.withLock { $0[round] = true }
            } catch OutboxError.movedAway(pulled.id) {
                // The move came first, or may have.
            } catch {
                failures.withLock { $0.append(String(describing: error)) }
            }
        }, { round in
            do {
                guard try outbox.takeOver(jobs[round].id) else { return }
                let read = try outbox.readJob(at: outbox.takeoverURL(jobs[round].id))
                sawPull.withLock { $0[round] = read.reachedTransfer }
            } catch {
                failures.withLock { $0.append(String(describing: error)) }
            }
        })
        #expect(failures.withLock { $0 }.isEmpty)
        let written = wrote.withLock { $0 }
        let seen = sawPull.withLock { $0 }
        for (round, job) in jobs.enumerated() {
            #expect(seen[round] != nil, "round \(round): not moved")
            if written[round] { #expect(seen[round] == true, "round \(round): a pull the app did not see") }
            #expect(entries(outbox.takeoverURL(job.id)) == before)
        }
        let wins = written.filter { $0 }.count
        #expect(wins > 0 && wins < rounds, "the write won \(wins) of \(rounds)")
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
    }

    // MARK: The sheet's settlement

    func target(_ job: OutboxJob) -> OutboxJob {
        var job = job
        job.target = .init(peer: "THINKBOOK-1", title: "thinkbook")
        return job
    }

    @Test func settlingEachWay() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let journal = try SentFilesJournal(root: temp.url)

        let sent = target(try heldJob(outbox))
        guard case .sent(let finished) = SheetPolicy.settlement(of: sent, after: .sent) else {
            Issue.record("sent"); return
        }
        #expect(outbox.settleSheetJob(.sent(finished), sentFiles: journal, now: t0) == .removed)
        #expect(journal.contains(sent.id))

        let declined = try heldJob(outbox)
        #expect(outbox.settleSheetJob(SheetPolicy.settlement(of: declined, after: .declined), sentFiles: journal) == .removed)
        let cancelled = try heldJob(outbox)
        #expect(outbox.settleSheetJob(SheetPolicy.settlement(of: cancelled, after: .discarded), sentFiles: journal) == .removed)

        var waiting = try heldJob(outbox)
        waiting.lastKnownState = .waiting
        waiting.offer = .init(key: 3, boot: "BOOT-A")
        #expect(outbox.settleSheetJob(SheetPolicy.settlement(of: waiting, after: .new), sentFiles: journal) == .handedOff)
        let handedOff = try outbox.readJob(waiting.id, in: .ready)
        #expect(handedOff.lastKnownState == .new && handedOff.offer == nil)

        #expect(entries(outbox.url(of: .sheet)).isEmpty)
        #expect(outbox.jobs(in: .ready).jobs.map(\.id) == [waiting.id])
        #expect(journal.pending().records.map(\.id) == [sent.id])
    }

    /// Delivered, but the app took the job over just before: the SentFiles record is still
    /// written, so the takeover removes the job rather than leave it waiting for a tap.
    @Test func aDeliveryAfterATakeoverIsStillRecorded() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let journal = try SentFilesJournal(root: temp.url)
        var pulled = target(try heldJob(outbox))
        pulled.lastKnownState = .transferring
        pulled.reachedTransfer = true
        try outbox.writeJob(pulled, in: .sheet)
        #expect(try outbox.takeOver(pulled.id))   // the app's sweep, cut short after the move

        guard case .sent(let finished) = SheetPolicy.settlement(of: pulled, after: .sent) else {
            Issue.record("sent"); return
        }
        #expect(outbox.settleSheetJob(.sent(finished), sentFiles: journal) == .takenOver)
        #expect(journal.contains(pulled.id))
        let report = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: journal.contains,
                                              currentBoot: nil)
        #expect(report.removed == [pulled.id])
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
    }

    /// The sheet was killed between writing its Cancel and removing the job: the takeover
    /// removes it rather than sends it.
    @Test func aCancelledJobLeftBehindIsNeverSent() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        var waiting = try heldJob(outbox)
        waiting.lastKnownState = .waiting
        waiting.offer = .init(key: 3, boot: "BOOT-A")
        guard case .discard(let cancelled) = SheetPolicy.settlement(of: waiting, after: .discarded) else {
            Issue.record("not discarded"); return
        }
        try outbox.writeJob(cancelled, in: .sheet)
        let report = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false },
                                              currentBoot: "BOOT-A")
        #expect(report.removed == [waiting.id])
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
    }

    /// A hand-off whose write fails (here: no file may be added to sheet/) is not handed off: the
    /// job stays for the app's takeover, which rewrites it. ready/ never gets the job keyed as
    /// offered.
    @Test func aHandOffWhoseWriteFailsIsLeftForTheTakeover() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let journal = try SentFilesJournal(root: temp.url)
        var waiting = try heldJob(outbox)
        waiting.lastKnownState = .waiting
        waiting.offer = .init(key: 3, boot: "BOOT-A")
        try outbox.writeJob(waiting, in: .sheet)
        let sheet = outbox.url(of: .sheet)
        try denyAddingFiles(sheet)
        let end = outbox.settleSheetJob(SheetPolicy.settlement(of: waiting, after: .new), sentFiles: journal)
        try denyAddingFiles(sheet, false)
        #expect(end == .leftForTakeover)
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)

        let report = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false },
                                              currentBoot: "BOOT-A")
        #expect(report.takenOver.map(\.id) == [waiting.id])
        let fresh = try outbox.readJob(waiting.id, in: .ready)
        #expect(fresh.lastKnownState == .new && fresh.offer == nil)
    }

    /// A decline or cancel whose final write and removal both fail (here: no file may be added to
    /// sheet/, no folder to trash/) never reaches the receiver: job.json is deleted, so the
    /// takeover lists the job as unreadable instead of sending it as it was offered.
    @Test(arguments: [FileSendGate.Outcome.declined, .discarded])
    func aSettlementThatCannotBeWrittenOrRemovedIsNeverSent(outcome: FileSendGate.Outcome) throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let journal = try SentFilesJournal(root: temp.url)
        var waiting = try heldJob(outbox)
        waiting.lastKnownState = .waiting
        waiting.offer = .init(key: 3, boot: "BOOT-A")
        try outbox.writeJob(waiting, in: .sheet)
        let sheet = outbox.url(of: .sheet)
        let trash = sheet.deletingLastPathComponent().appending(path: "trash", directoryHint: .isDirectory)
        try denyAddingFiles(sheet)
        try denyAddingFiles(trash, permission: "add_subdirectory")
        let end = outbox.settleSheetJob(SheetPolicy.settlement(of: waiting, after: outcome), sentFiles: journal)
        try denyAddingFiles(trash, false, permission: "add_subdirectory")
        try denyAddingFiles(sheet, false)
        #expect(end == .leftForTakeover)

        let report = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false },
                                              currentBoot: "BOOT-A")
        #expect(report.takenOver.isEmpty)
        #expect(report.unreadable == [waiting.id])
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
    }

    @Test func settlingAJobTheAppTookOver() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let journal = try SentFilesJournal(root: temp.url)
        for outcome in [FileSendGate.Outcome.declined, .discarded, .new, .reached(allWritten: true, stopped: false)] {
            let job = try heldJob(outbox)
            #expect(try outbox.takeOver(job.id))
            #expect(outbox.settleSheetJob(SheetPolicy.settlement(of: job, after: outcome), sentFiles: journal) == .takenOver)
        }
        #expect(entries(outbox.url(of: .sheet)).isEmpty)
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
    }
}

/// The app's takeover sweep.
@Suite struct SheetTakeoverSweepTests {
    let boot = "BOOT-A"

    func held(_ outbox: Outbox, _ change: (inout OutboxJob) -> Void = { _ in }) throws -> OutboxJob {
        var job = try heldJob(outbox)
        change(&job)
        try outbox.writeJob(job, in: .sheet)
        return job
    }

    @Test func eachJobBySheetState() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let now = t0
        let live = try held(outbox) { $0.lastKnownState = .waiting; $0.offer = .init(key: 1, boot: boot) }
        let waiting = try held(outbox) { $0.lastKnownState = .waiting; $0.offer = .init(key: 2, boot: boot) }
        let pulling = try held(outbox) {
            $0.lastKnownState = .transferring; $0.reachedTransfer = true; $0.offer = .init(key: 3, boot: boot)
        }
        let finished = try held(outbox) { $0.lastKnownState = .finished; $0.reachedTransfer = true }
        let recorded = try held(outbox) { $0.lastKnownState = .transferring; $0.reachedTransfer = true }
        let leaseFile = SheetLeaseFile(root: temp.url)
        let lease = SheetLease(job: live.id, stage: .waiting, renewedAt: now - 5, boot: boot)
        #expect(try leaseFile.acquire(lease, now: now) == .acquired)

        let report = outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: { $0 == recorded.id }, currentBoot: boot,
                                              now: now)

        #expect(report.kept == [live.id])
        #expect(Set(report.removed) == [finished.id, recorded.id])
        #expect(Set(report.takenOver.map(\.id)) == [waiting.id, pulling.id])
        #expect(report.retry.isEmpty)
        #expect(outbox.jobs(in: .sheet).jobs == [live])

        let fresh = try outbox.readJob(waiting.id, in: .ready)
        #expect(fresh.lastKnownState == .new && fresh.offer == nil && !fresh.reachedTransfer)
        let cut = try outbox.readJob(pulling.id, in: .ready)
        #expect(cut.lastKnownState == .failed && cut.reachedTransfer)
        #expect(cut.lastError == SheetPolicy.unconfirmedError)
        #expect(Set(outbox.jobs(in: .ready).jobs.map(\.id)) == [waiting.id, pulling.id])
        #expect(entries(outbox.directory.appending(path: "trash")).isEmpty)
        #expect(entries(outbox.takeoverDirectory).isEmpty)
    }

    /// The sweep decides on job.json as it is after the move. Here the sheet records its pull
    /// after the sweep has chosen the job and just before it moves it: the pull is never
    /// forgotten. (Deciding on a read made before the move would hand the app `new`.)
    @Test func theSweepReadsJobJSONAfterTheMove() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try heldJob(outbox)
        let gate = FileSendGate(outbox: outbox, boot: boot)
        #expect(gate.startConnecting())
        #expect(gate.offering(9, job: job))
        var pulled = false
        let report = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false },
                                              currentBoot: boot, now: .now, betweenReads: {},
                                              beforeMove: { _ in pulled = gate.startPull() })
        #expect(pulled)
        #expect(report.takenOver.map(\.id) == [job.id])
        let taken = try outbox.readJob(job.id, in: .ready)
        #expect(taken.reachedTransfer && taken.lastKnownState == .failed)
        #expect(taken.lastError == SheetPolicy.unconfirmedError)

        // And the other order: taken over first, so the pull is refused and the job is new.
        let other = try heldJob(outbox)
        let late = FileSendGate(outbox: outbox, boot: boot)
        #expect(late.startConnecting())
        #expect(late.offering(10, job: other))
        outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false }, currentBoot: boot)
        #expect(!late.startPull())
        let fresh = try outbox.readJob(other.id, in: .ready)
        #expect(fresh.lastKnownState == .new && fresh.offer == nil && !fresh.reachedTransfer)
    }

    @Test func aLeaseForAnotherJobOrBootDoesNotHold() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let leaseFile = SheetLeaseFile(root: temp.url)
        let first = try heldJob(outbox)
        let other = SheetLease(job: UUID(), renewedAt: t0, boot: boot)
        #expect(try leaseFile.acquire(other, now: t0) == .acquired)
        #expect(outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: { _ in false }, currentBoot: boot, now: t0)
            .takenOver.map(\.id) == [first.id])
        try leaseFile.release(other, now: t0)
        let second = try heldJob(outbox)
        let otherBoot = SheetLease(job: second.id, renewedAt: t0, boot: "BOOT-B")
        #expect(try leaseFile.acquire(otherBoot, now: t0) == .acquired)
        #expect(outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: { _ in false }, currentBoot: boot, now: t0)
            .takenOver.map(\.id) == [second.id])
        // A released lease holds its own job no more.
        try leaseFile.release(otherBoot, now: t0)
        let third = try heldJob(outbox)
        let mine = SheetLease(job: third.id, renewedAt: t0, boot: boot)
        #expect(try leaseFile.acquire(mine, now: t0) == .acquired)
        try leaseFile.release(mine, now: t0)
        #expect(outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: { _ in false }, currentBoot: boot, now: t0)
            .takenOver.map(\.id) == [third.id])
    }

    /// A sheet acquires its lease before it holds its job, and the sweep reads the lease after
    /// listing sheet/: a live sheet's job is never taken.
    @Test func aLiveSheetsJobIsKept() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let leaseFile = SheetLeaseFile(root: temp.url)
        let staged = try stageComplete(outbox)
        let lease = SheetLease(job: staged.id, renewedAt: .now, boot: boot)
        #expect(try leaseFile.acquire(lease) == .acquired)
        try outbox.hold(staged.id)
        let report = outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: { _ in true }, currentBoot: boot)
        #expect(report.kept == [staged.id] && report.takenOver.isEmpty && report.removed.isEmpty)
        #expect(outbox.jobs(in: .sheet).jobs == [staged])
    }

    /// A sheet that acquires and holds between the sweep's two reads: its lease is read after its
    /// job could have been listed, so the job is left alone. (Reading the lease first would see
    /// none and take the live sheet's job.)
    @Test func aSheetStartingBetweenTheReadsIsLeftAlone() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let leaseFile = SheetLeaseFile(root: temp.url)
        let staged = try stageComplete(outbox)
        let report = outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: { _ in false }, currentBoot: boot, now: .now,
                                              betweenReads: {
                                                  _ = try? leaseFile.acquire(SheetLease(job: staged.id, renewedAt: .now, boot: boot))
                                                  try? outbox.hold(staged.id)
                                              }, beforeMove: { _ in })
        #expect(report.takenOver.isEmpty && report.removed.isEmpty)
        #expect(outbox.jobs(in: .sheet).jobs == [staged])
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
    }

    /// The app was killed after the move and before the rewrite: the next sweep finishes the
    /// takeover. ready/ never sees the job as the sheet wrote it (waiting, under the sheet's key,
    /// which ReofferPolicy would offer again under the same key).
    @Test func aTakeoverCutShortIsFinishedByTheNextSweep() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let waiting = try held(outbox) { $0.lastKnownState = .waiting; $0.offer = .init(key: 4, boot: boot) }
        #expect(try outbox.takeOver(waiting.id))
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
        #expect(outbox.pendingSummary().count == 1)

        let report = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false },
                                              currentBoot: boot)
        #expect(report.takenOver.map(\.id) == [waiting.id])
        let fresh = try outbox.readJob(waiting.id, in: .ready)
        #expect(fresh.lastKnownState == .new && fresh.offer == nil)
        #expect(ReofferPolicy.decide(job: fresh, currentBoot: boot, heldTransfer: .none, now: .now,
                                     trigger: .automatic) == .offer(reuseKey: nil))
        #expect(entries(outbox.takeoverDirectory).isEmpty)
    }

    /// The rewrite fails (here: no file may be added to the job's folder): the job stays out of
    /// ready/ and is retried, never left there under the sheet's key.
    @Test func aFailedRewriteKeepsTheJobOutOfReady() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let waiting = try held(outbox) { $0.lastKnownState = .waiting; $0.offer = .init(key: 4, boot: boot) }
        #expect(try outbox.takeOver(waiting.id))
        let folder = outbox.takeoverURL(waiting.id)
        try denyAddingFiles(folder)
        let failed = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false },
                                              currentBoot: boot)
        #expect(failed.retry == [waiting.id] && failed.takenOver.isEmpty)
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
        try? denyAddingFiles(outbox.jobURL(waiting.id, in: .ready), false)   // only if it moved after all
        try denyAddingFiles(folder, false)
        #expect(try outbox.readJob(at: folder) == waiting)

        let retried = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false },
                                               currentBoot: boot)
        #expect(retried.takenOver.map(\.id) == [waiting.id])
        #expect(try outbox.readJob(waiting.id, in: .ready).offer == nil)
    }

    @Test func anUnreadableJobIsMovedAsItIs() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try heldJob(outbox)
        try Data("{".utf8).write(to: outbox.jobURL(job.id, in: .sheet).appending(path: Outbox.jobFileName))
        let report = outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false }, currentBoot: boot)
        #expect(report.unreadable == [job.id])
        #expect(outbox.jobs(in: .ready).unreadable.map(\.folderName) == [job.id.uuidString])
    }

    @Test func oldTemporariesGoFreshOnesStay() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let sheet = outbox.url(of: .sheet)
        let old = ".\(UUID().uuidString)-\(UUID().uuidString).job.tmp"
        let fresh = ".\(UUID().uuidString)-\(UUID().uuidString).job.tmp"
        for name in [old, fresh] { try Data("{}".utf8).write(to: sheet.appending(path: name)) }
        try FileManager.default.setAttributes([.modificationDate: Date.now - 2 * 3600],
                                              ofItemAtPath: sheet.appending(path: old).path)
        outbox.takeOverSheetJobs(leaseFile: SheetLeaseFile(root: temp.url), isSent: { _ in false }, currentBoot: boot)
        #expect(entries(sheet) == [fresh])
    }
}
