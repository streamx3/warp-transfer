// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

/// What the app does around sheet/ (P3): where a job is, what a delivery record does to it, and
/// when the app sweeps again.
@Suite struct SentFilesImportTests {
    let boot = "BOOT-A"

    @Test func eachPlace() {
        #expect(SentFilesImport.action(jobAt: nil, inUse: false) == .removeRecord)
        #expect(SentFilesImport.action(jobAt: .sheet, inUse: false) == .keep)
        #expect(SentFilesImport.action(jobAt: .takeover, inUse: false) == .keep)
        #expect(SentFilesImport.action(jobAt: .ready, inUse: false) == .removeJob(.ready))
        #expect(SentFilesImport.action(jobAt: .ready, inUse: true) == .keep)
        #expect(SentFilesImport.action(jobAt: .sending, inUse: false) == .removeJob(.sending))
        #expect(SentFilesImport.action(jobAt: .sending, inUse: true) == .keep)
    }

    @Test func whereAJobIs() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        #expect(outbox.place(of: UUID()) == nil)
        let held = try heldJob(outbox)
        #expect(outbox.place(of: held.id) == .sheet)
        #expect(try outbox.takeOver(held.id))
        #expect(outbox.place(of: held.id) == .takeover)
        let ready = try readyJob(outbox)
        #expect(outbox.place(of: ready.id) == .ready)
        #expect(try outbox.claim(ready.id) != nil)
        #expect(outbox.place(of: ready.id) == .sending)
        #expect(try outbox.remove(ready.id, from: .sending))
        #expect(outbox.place(of: ready.id) == nil)
        // Staging is the sheet's own while it prepares; nothing there is the app's.
        let staged = try stageComplete(outbox)
        #expect(outbox.place(of: staged.id) == nil)
    }

    /// The sweep, then the import, as the app runs them. The sheet froze mid-pull, the app took
    /// its job over (to wait for a tap), and then the sheet thawed with the delivery confirmed:
    /// its record removes the taken-over job, then itself.
    @Test func aRecordRemovesAJobTakenOverBeforeIt() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let journal = try SentFilesJournal(root: temp.url)
        let leaseFile = SheetLeaseFile(root: temp.url)
        var job = try heldJob(outbox)
        job.target = .init(peer: "THINKBOOK-1", title: "thinkbook")
        job.lastKnownState = .transferring
        job.reachedTransfer = true
        try outbox.writeJob(job, in: .sheet)

        let report = outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: journal.contains, currentBoot: boot, now: t0)
        #expect(report.takenOver.map(\.id) == [job.id])
        let delivered = try #require(SentFilesRecord(job: job, sentAt: t0))
        #expect(try journal.record(delivered))

        let record = try #require(journal.pending().records.first)
        #expect(record.peer == "THINKBOOK-1")
        #expect(SentFilesImport.action(jobAt: outbox.place(of: record.id), inUse: false) == .removeJob(.ready))
        #expect(try outbox.remove(record.id, from: .ready))
        #expect(SentFilesImport.action(jobAt: outbox.place(of: record.id), inUse: false) == .removeRecord)
        try journal.remove(record.id)
        #expect(journal.pending().records.isEmpty && outbox.jobs(in: .ready).jobs.isEmpty)
    }

    /// A record whose job the sheet still holds waits: the sheet removes the job itself, or the
    /// sweep does once the lease is gone, because the record says delivered. Removing the record
    /// first would let the sweep hand a delivered job to the app.
    @Test func aRecordWaitsForTheSweep() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let journal = try SentFilesJournal(root: temp.url)
        let leaseFile = SheetLeaseFile(root: temp.url)
        var job = try heldJob(outbox)
        job.target = .init(peer: "THINKBOOK-1", title: "thinkbook")
        job.lastKnownState = .transferring
        job.reachedTransfer = true
        try outbox.writeJob(job, in: .sheet)
        let lease = SheetLease(job: job.id, stage: .settling, renewedAt: t0, boot: boot)
        #expect(try leaseFile.acquire(lease, now: t0) == .acquired)
        let delivered = try #require(SentFilesRecord(job: job, sentAt: t0))
        #expect(try journal.record(delivered))

        // The sheet is killed after its record, before it removes the job.
        var report = outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: journal.contains, currentBoot: boot, now: t0)
        #expect(report.kept == [job.id])
        #expect(SentFilesImport.action(jobAt: outbox.place(of: job.id), inUse: false) == .keep)
        #expect(report.wantsAnotherSweep(jobsInSheet: outbox.jobs(in: .sheet).jobs.count))

        report = outbox.takeOverSheetJobs(leaseFile: leaseFile, isSent: journal.contains, currentBoot: boot, now: t0 + 30)
        #expect(report.removed == [job.id] && report.takenOver.isEmpty)
        #expect(SentFilesImport.action(jobAt: outbox.place(of: job.id), inUse: false) == .removeRecord)
        #expect(!report.wantsAnotherSweep(jobsInSheet: outbox.jobs(in: .sheet).jobs.count))
    }

    @Test func anotherSweepWhileSheetHoldsAJobOrATakeoverWasCutShort() {
        var report = Outbox.SheetSweepReport()
        #expect(!report.wantsAnotherSweep(jobsInSheet: 0))
        #expect(report.wantsAnotherSweep(jobsInSheet: 1))
        report.retry = [UUID()]
        #expect(report.wantsAnotherSweep(jobsInSheet: 0))
        report.retry = []
        report.takenOver = [filesJob()]
        report.removed = [UUID()]
        report.unreadable = [UUID()]
        #expect(!report.wantsAnotherSweep(jobsInSheet: 0))
    }
}
