// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation
import Synchronization
import Testing
@testable import OutboxKit

@Suite struct OutboxFolderTests {
    @Test func initCreatesFoldersExcludedFromBackup() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        #expect(entries(outbox.directory) == ["ready", "sending", "sheet", "staging", "takeover", "trash"])
        let values = try outbox.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        // Opening it again is harmless.
        _ = try Outbox(root: temp.url)
    }

    @Test func stagingIsNeverListed() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let staged = try stageComplete(outbox)
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
        #expect(outbox.jobs(in: .sending).jobs.isEmpty)
        #expect(outbox.pendingSummary() == .init(count: 0, bytes: 0))

        try outbox.commit(staged.id)
        #expect(outbox.jobs(in: .ready).jobs == [staged])
    }

    @Test func stageRefusesAnExistingFolder() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        #expect(throws: (any Error).self) { try outbox.stage(id) }
        #expect(entries(outbox.jobURL(id, in: .staging)) == [Outbox.aliveFileName, Outbox.itemsFolderName])
    }

    @Test func commitIsOneRename() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox, names: ["a.txt", "b.txt"])
        let before = try #require(inode(outbox.jobURL(job.id, in: .staging)))
        let itemBefore = inode(outbox.itemsURL(job.id, in: .staging).appending(path: "a.txt"))

        try outbox.commit(job.id)

        // The same folder and the same files, now under ready/: nothing was copied.
        #expect(inode(outbox.jobURL(job.id, in: .ready)) == before)
        #expect(inode(outbox.itemsURL(job.id, in: .ready).appending(path: "a.txt")) == itemBefore)
        #expect(entries(outbox.url(of: .staging)).isEmpty)
        #expect(try outbox.readJob(job.id, in: .ready) == job)
    }

    @Test func commitNeverOverwrites() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox)
        let occupant = outbox.jobURL(job.id, in: .ready)
        try FileManager.default.createDirectory(at: occupant, withIntermediateDirectories: false)
        try Data("first".utf8).write(to: occupant.appending(path: "marker"))

        #expect(throws: OutboxError.alreadyExists(occupant.path)) { try outbox.commit(job.id) }
        #expect(entries(occupant) == ["marker"])
        #expect(try outbox.readJob(job.id, in: .staging) == job)
    }

    @Test func aPartlyWrittenJobNeverReachesReady() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try Data("x".utf8).write(to: outbox.itemsURL(id, in: .staging).appending(path: "a.txt"))

        // No job.json yet.
        #expect(throws: OutboxError.self) { try outbox.commit(id) }
        #expect(outbox.jobs(in: .ready).jobs.isEmpty && entries(outbox.url(of: .ready)).isEmpty)

        // A job.json that lists an item still being copied.
        try outbox.writeJob(filesJob(id, [.init(name: "a.txt", bytes: 1), .init(name: "b.mov", bytes: 9)]),
                            in: .staging)
        #expect(throws: OutboxError.self) { try outbox.commit(id) }
        #expect(entries(outbox.url(of: .ready)).isEmpty)

        // A job.json cut short.
        try Data(#"{"v":1,"id":"#.utf8).write(to: outbox.jobURL(id, in: .staging).appending(path: "job.json"))
        #expect(throws: OutboxError.self) { try outbox.commit(id) }
        #expect(entries(outbox.url(of: .ready)).isEmpty)

        // A job.json for another job.
        try outbox.writeJob(filesJob(id, [.init(name: "a.txt", bytes: 1)]), in: .staging)
        let other = filesJob(UUID(), [.init(name: "a.txt", bytes: 1)])
        try other.encoded().write(to: outbox.jobURL(id, in: .staging).appending(path: "job.json"))
        #expect(throws: OutboxError.self) { try outbox.commit(id) }

        // An item name that is not a single component.
        try outbox.writeJob(filesJob(id, [.init(name: "../a.txt", bytes: 1)]), in: .staging)
        #expect(throws: OutboxError.self) { try outbox.commit(id) }

        // Complete at last.
        try outbox.writeJob(filesJob(id, [.init(name: "a.txt", bytes: 1)]), in: .staging)
        try outbox.commit(id)
        #expect(outbox.jobs(in: .ready).jobs.map(\.id) == [id])
    }

    @Test func anInterruptedJobIsNotCommitted() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox)
        #expect(try outbox.markInterrupted(job.id))
        #expect(entries(outbox.url(of: .staging)) == [job.id.uuidString + Outbox.interruptedSuffix])
        #expect(throws: OutboxError.interrupted(job.id)) { try outbox.commit(job.id) }
        #expect(entries(outbox.url(of: .ready)).isEmpty)
        // The extension's later writes fail rather than make the folder again.
        #expect(throws: (any Error).self) { try outbox.heartbeat(job.id) }
        #expect(throws: (any Error).self) { try outbox.writeJob(job, in: .staging) }
        #expect(throws: OutboxError.notFound(job.id)) {
            try outbox.addItem(copying: outbox.interruptedURL(job.id).appending(path: "job.json"), suggestedName: nil,
                               into: job.id)
        }
        #expect(entries(outbox.url(of: .staging)) == [job.id.uuidString + Outbox.interruptedSuffix])
        // Interrupting again, or after a commit, reports that the job had gone.
        #expect(try outbox.markInterrupted(job.id) == false)
        let committed = try readyJob(outbox)
        #expect(try outbox.markInterrupted(committed.id) == false)
        #expect(outbox.jobs(in: .ready).jobs == [committed])
    }

    @Test func commitOfAVanishedJobSaysNotFound() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let never = UUID()
        #expect(throws: OutboxError.notFound(never)) { try outbox.commit(never) }

        // Cancelled, or swept as abandoned while the sheet sat suspended.
        let swept = try stageComplete(outbox)
        try outbox.remove(swept.id, from: .staging)
        #expect(throws: OutboxError.notFound(swept.id)) { try outbox.commit(swept.id) }
    }

    @Test func commitAndInterruptHaveExactlyOneWinner() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        for _ in 0..<300 {
            let job = try stageComplete(outbox)
            let committed = Mutex(false)
            let interrupted = Mutex(false)
            let failures = Mutex<[String]>([])
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                do {
                    if i == 0 {
                        try outbox.commit(job.id)
                        committed.withLock { $0 = true }
                    } else {
                        let won = try outbox.markInterrupted(job.id)
                        interrupted.withLock { $0 = won }
                    }
                } catch OutboxError.interrupted(job.id) where i == 0 {
                    // The commit lost, and says why.
                } catch {
                    failures.withLock { $0.append(String(describing: error)) }
                }
            }
            let didCommit = committed.withLock { $0 }
            let didInterrupt = interrupted.withLock { $0 }
            #expect(didCommit != didInterrupt)
            #expect(failures.withLock { $0 }.isEmpty)
            #expect((inode(outbox.jobURL(job.id, in: .ready)) != nil) == didCommit)
            #expect((inode(outbox.interruptedURL(job.id)) != nil) == didInterrupt)
            #expect(inode(outbox.jobURL(job.id, in: .ready).appending(path: "interrupted")) == nil)
        }
    }

    @Test func commitRefusesEmptyJobs() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)

        try outbox.writeJob(filesJob(id, []), in: .staging)
        #expect(throws: OutboxError.incomplete(id, "no items")) { try outbox.commit(id) }
        for blank in ["", " \n\t"] {
            try outbox.writeJob(OutboxJob(id: id, createdAt: t0, payload: .text(blank), compress: false), in: .staging)
            #expect(throws: OutboxError.incomplete(id, "the text is empty")) { try outbox.commit(id) }
        }
        #expect(entries(outbox.url(of: .ready)).isEmpty)

        try outbox.writeJob(OutboxJob(id: id, createdAt: t0, payload: .text("hi"), compress: false), in: .staging)
        try outbox.commit(id)
    }

    @Test func commitRefusesANameListedTwice() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox, names: ["a.txt"])
        try outbox.writeJob(filesJob(job.id, [.init(name: "a.txt", bytes: 5), .init(name: "A.TXT", bytes: 5)]),
                            in: .staging)
        #expect(throws: OutboxError.incomplete(job.id, #"item "A.TXT" is listed twice"#)) { try outbox.commit(job.id) }
    }

    @Test func commitRefusesSizesThatOverflow() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox, names: ["a", "b"])
        try outbox.writeJob(filesJob(job.id, [.init(name: "a", bytes: .max), .init(name: "b", bytes: 1)]), in: .staging)
        #expect(throws: OutboxError.incomplete(job.id, "the item sizes overflow")) { try outbox.commit(job.id) }
    }

    @Test func commitRefusesATopLevelLink() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try FileManager.default.createSymbolicLink(atPath: outbox.itemsURL(id, in: .staging).appending(path: "a.txt").path,
                                                   withDestinationPath: "/etc/hosts")
        try outbox.writeJob(filesJob(id, [.init(name: "a.txt", bytes: 1)]), in: .staging)
        #expect(throws: OutboxError.incomplete(id, #"item "a.txt" is neither a file nor a folder"#)) {
            try outbox.commit(id)
        }
        #expect(entries(outbox.url(of: .ready)).isEmpty)
    }

    @Test func commitRefusesAJobWhileACopyIsInProgress() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox)
        let partials = outbox.jobURL(job.id, in: .staging).appending(path: Outbox.partialFolderName)
        try FileManager.default.createDirectory(at: partials, withIntermediateDirectories: false)
        try Data("half".utf8).write(to: partials.appending(path: UUID().uuidString))

        #expect(throws: OutboxError.incomplete(job.id, "an item is still being copied")) { try outbox.commit(job.id) }
        #expect(entries(outbox.url(of: .ready)).isEmpty)

        try FileManager.default.removeItem(at: partials.appending(path: entries(partials)[0]))
        try outbox.commit(job.id)
    }

    @Test func claimAndRequeue() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        var job = try readyJob(outbox)

        let folder = try #require(try outbox.claim(job.id))
        #expect(folder == outbox.jobURL(job.id, in: .sending))
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)

        job.lastKnownState = .waiting
        try outbox.writeJob(job, in: .sending)
        #expect(outbox.jobs(in: .sending).jobs == [job])

        #expect(try outbox.requeue(job.id) == outbox.jobURL(job.id, in: .ready))
        #expect(outbox.jobs(in: .ready).jobs == [job])
        #expect(try outbox.requeue(job.id) == nil)
    }

    @Test func claimOfAVanishedJobReturnsNil() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        #expect(try outbox.claim(UUID()) == nil)

        let job = try readyJob(outbox)
        #expect(try outbox.claim(job.id) != nil)
        #expect(try outbox.claim(job.id) == nil)

        let removed = try readyJob(outbox)
        #expect(try outbox.remove(removed.id, from: .ready))
        #expect(try outbox.claim(removed.id) == nil)
    }

    @Test func aClaimOntoAnOccupiedSendingFolderThrows() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try readyJob(outbox)
        let occupant = outbox.jobURL(job.id, in: .sending)
        try FileManager.default.createDirectory(at: occupant, withIntermediateDirectories: false)
        #expect(throws: OutboxError.alreadyExists(occupant.path)) { try outbox.claim(job.id) }
        #expect(outbox.jobs(in: .ready).jobs == [job])
    }

    @Test func concurrentClaimsHaveExactlyOneWinner() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let jobs = try (0..<25).map { _ in try readyJob(outbox).id }
        let claimers = 8
        for id in jobs {
            let wins = Mutex(0)
            let failures = Mutex<[String]>([])
            DispatchQueue.concurrentPerform(iterations: claimers) { _ in
                do {
                    if try outbox.claim(id) != nil { wins.withLock { $0 += 1 } }
                } catch {
                    failures.withLock { $0.append(String(describing: error)) }
                }
            }
            #expect(wins.withLock { $0 } == 1)
            // The losers see "already gone", never an error.
            let errors = failures.withLock { $0 }
            #expect(errors.isEmpty, "\(errors)")
        }
        #expect(outbox.jobs(in: .sending).jobs.count == jobs.count)
        #expect(outbox.jobs(in: .ready).jobs.isEmpty)
    }

    @Test func removeGoesThroughTrash() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try readyJob(outbox)
        #expect(try outbox.remove(job.id, from: .ready))
        #expect(entries(outbox.url(of: .ready)).isEmpty)
        #expect(entries(outbox.directory.appending(path: "trash")).isEmpty)
        #expect(try outbox.remove(job.id, from: .ready) == false)

        // The extension's Cancel removes its own staging folder.
        let staged = try stageComplete(outbox)
        #expect(try outbox.remove(staged.id, from: .staging))
        #expect(entries(outbox.url(of: .staging)).isEmpty)
    }

    @Test func writeJobNeverRecreatesAGoneFolder() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try readyJob(outbox)
        try outbox.remove(job.id, from: .ready)
        #expect(throws: (any Error).self) { try outbox.writeJob(job, in: .ready) }
        #expect(entries(outbox.url(of: .ready)).isEmpty)
    }

    @Test func unreadableJobsAreReportedNotThrown() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let good = try readyJob(outbox)
        let ready = outbox.url(of: .ready)

        let corrupt = UUID()
        try FileManager.default.createDirectory(at: ready.appending(path: corrupt.uuidString), withIntermediateDirectories: false)
        try Data("{".utf8).write(to: ready.appending(path: "\(corrupt.uuidString)/job.json"))

        let newer = UUID()
        try FileManager.default.createDirectory(at: ready.appending(path: newer.uuidString), withIntermediateDirectories: false)
        let newerJSON = String(decoding: try filesJob(newer).encoded(), as: UTF8.self)
            .replacingOccurrences(of: #""v":1"#, with: #""v":2"#)
        try Data(newerJSON.utf8).write(to: ready.appending(path: "\(newer.uuidString)/job.json"))

        let empty = UUID()
        try FileManager.default.createDirectory(at: ready.appending(path: empty.uuidString), withIntermediateDirectories: false)

        let misnamed = UUID()
        try FileManager.default.createDirectory(at: ready.appending(path: misnamed.uuidString), withIntermediateDirectories: false)
        try filesJob().encoded().write(to: ready.appending(path: "\(misnamed.uuidString)/job.json"))

        // Not job folders at all: ignored.
        try Data().write(to: ready.appending(path: ".DS_Store"))
        try FileManager.default.createDirectory(at: ready.appending(path: "notes"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: ready.appending(path: UUID().uuidString.lowercased()),
                                                withIntermediateDirectories: false)

        let listing = outbox.jobs(in: .ready)
        #expect(listing.jobs == [good])
        #expect(Set(listing.unreadable.map(\.folderName))
                == Set([corrupt, newer, empty, misnamed].map(\.uuidString)))
        #expect(listing.unreadable.first { $0.folderName == newer.uuidString }?.reason
                == OutboxError.unsupportedSchema(2).description)
    }

    @Test func jobsAreListedOldestFirst() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        var ids: [UUID] = []
        for age in [3.0, 1.0, 2.0] {
            let id = UUID()
            try outbox.stage(id)
            try Data("a".utf8).write(to: outbox.itemsURL(id, in: .staging).appending(path: "a.txt"))
            try outbox.writeJob(filesJob(id, [.init(name: "a.txt", bytes: 1)], createdAt: t0 - age * 60), in: .staging)
            try outbox.commit(id)
            ids.append(id)
        }
        #expect(outbox.jobs(in: .ready).jobs.map(\.id) == [ids[0], ids[2], ids[1]])
    }

    @Test func pendingSummaryCountsReadyAndSending() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        try readyJob(outbox, names: ["abc", "defgh"])                     // 3 + 5 bytes
        let text = OutboxJob(createdAt: t0, payload: .text("hello"), compress: false)
        try outbox.stage(text.id)
        try outbox.writeJob(text, in: .staging)
        try outbox.commit(text.id)
        _ = try outbox.claim(text.id)
        try stageComplete(outbox, names: ["not counted"])                  // still staging
        #expect(outbox.pendingSummary() == .init(count: 2, bytes: 13))
    }

    @Test func pendingSummarySkipsFinishedAndDeclinedJobs() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        try readyJob(outbox, names: ["abc"])
        try readyJob(outbox, names: ["finished"], state: .finished)
        var declined = try readyJob(outbox, names: ["declined"])
        _ = try outbox.claim(declined.id)
        declined.lastKnownState = .declined
        try outbox.writeJob(declined, in: .sending)
        #expect(outbox.pendingSummary() == .init(count: 1, bytes: 3))
    }

    @Test func pendingSummaryCountsAMovedJobOnce() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try readyJob(outbox, names: ["abc"])

        // The passes read sheet/, takeover/, ready/, sending/, then ready/ again; the hook runs
        // between them.
        // Claimed by the app between the reads of ready/ and sending/.
        var pass = 0
        var summary = outbox.pendingSummary {
            pass += 1
            if pass == 3 { _ = try? outbox.claim(job.id) }
        }
        #expect(summary == .init(count: 1, bytes: 3))

        // Requeued between them: missed by both, found by the second read of ready/.
        pass = 0
        summary = outbox.pendingSummary {
            pass += 1
            if pass == 3 { _ = try? outbox.requeue(job.id) }
        }
        #expect(summary == .init(count: 1, bytes: 3))

        // Claimed again after sending/ was read.
        pass = 0
        summary = outbox.pendingSummary {
            pass += 1
            if pass == 4 { _ = try? outbox.claim(job.id) }
        }
        #expect(summary == .init(count: 1, bytes: 3))
    }

    @Test func absurdSizesSaturateInsteadOfCrashing() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        try readyJob(outbox, names: ["abc"])
        // commit refuses such sizes, so write them the way only a buggy writer could.
        var job = try readyJob(outbox, names: ["a", "b"])
        _ = try outbox.claim(job.id)
        job.payload = .files([.init(name: "a", bytes: .max), .init(name: "b", bytes: 1)])
        try outbox.writeJob(job, in: .sending)
        #expect(outbox.pendingSummary() == .init(count: 2, bytes: .max))
    }

    @Test func noticeMarker() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try readyJob(outbox)
        #expect(!outbox.isNoticed(job.id))
        #expect(try outbox.markNoticed(job.id))
        #expect(outbox.isNoticed(job.id))
        #expect(try outbox.markNoticed(job.id))
        #expect(entries(outbox.jobURL(job.id, in: .ready)).contains(Outbox.noticeFileName))

        // It moves with the job, and listings ignore it.
        _ = try #require(try outbox.claim(job.id))
        #expect(outbox.isNoticed(job.id))
        #expect(outbox.jobs(in: .sending).jobs == [job])

        // A claimed job can be marked too.
        let other = try readyJob(outbox)
        _ = try #require(try outbox.claim(other.id))
        #expect(try outbox.markNoticed(other.id))
        #expect(outbox.isNoticed(other.id))

        // A job that has gone is not made again.
        try outbox.remove(job.id, from: .sending)
        #expect(try outbox.markNoticed(job.id) == false)
        #expect(!outbox.isNoticed(job.id))
        #expect(entries(outbox.url(of: .ready)).isEmpty)
        #expect(entries(outbox.url(of: .sending)) == [other.id.uuidString])
        // Nor is a job still in staging marked: the app does not own it.
        let staged = try stageComplete(outbox)
        #expect(try outbox.markNoticed(staged.id) == false)
        #expect(!entries(outbox.jobURL(staged.id, in: .staging)).contains(Outbox.noticeFileName))
    }
}

@Suite struct SweepTests {
    @Test func sweepMatrix() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let now = t0

        // A job whose sending process died: back to ready, state kept.
        var orphan = try readyJob(outbox)
        _ = try #require(try outbox.claim(orphan.id))
        orphan.lastKnownState = .waiting
        orphan.offer = .init(key: 42, boot: "boot")
        try outbox.writeJob(orphan, in: .sending)

        // Staging: fresh, at the limit, stale, interrupted, and never heartbeat.
        let fresh = try stageComplete(outbox, now: now - 60)
        let atLimit = try stageComplete(outbox, now: now - Outbox.staleStagingAge)
        try stageComplete(outbox, now: now - Outbox.staleStagingAge - 1)                // stale
        let interrupted = try stageComplete(outbox, now: now - 5)
        try outbox.markInterrupted(interrupted.id)
        let silent = try stageComplete(outbox, now: now)
        let silentFolder = outbox.jobURL(silent.id, in: .staging)
        try FileManager.default.removeItem(at: silentFolder.appending(path: Outbox.aliveFileName))
        try FileManager.default.setAttributes([.modificationDate: now - 2 * Outbox.staleStagingAge],
                                              ofItemAtPath: silentFolder.path)

        // Trash left by a delete that was cut short, including a read-only folder.
        let trash = outbox.directory.appending(path: "trash")
        let leftover = trash.appending(path: "\(UUID().uuidString)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: leftover.appending(path: "items/locked"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: leftover.appending(path: "items/locked/file"))
        #expect(chmod(leftover.appending(path: "items/locked").path, 0o555) == 0)

        let report = outbox.sweepAtLaunch(now: now)

        #expect(report.requeued == [orphan.id])
        #expect(report.interrupted == 3)
        #expect(try outbox.readJob(orphan.id, in: .ready) == orphan)
        #expect(entries(outbox.url(of: .sending)).isEmpty)
        #expect(Set(entries(outbox.url(of: .staging))) == Set([fresh.id, atLimit.id].map(\.uuidString)))
        #expect(entries(trash).isEmpty)
        // Kept staging folders are left exactly as they were.
        #expect(try outbox.readJob(fresh.id, in: .staging) == fresh)
    }

    @Test func sweepOfAnEmptyOutboxDoesNothing() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        #expect(outbox.sweepAtLaunch() == .init())
        #expect(entries(outbox.directory) == ["ready", "sending", "sheet", "staging", "takeover", "trash"])
    }

    @Test func sweepLeavesReadyJobsAlone() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try readyJob(outbox, state: .stopped)
        #expect(outbox.sweepAtLaunch(now: t0 + 30 * 24 * 3600) == .init())
        #expect(outbox.jobs(in: .ready).jobs == [job])
    }

    @Test func finishedOrHalfDeletedJobsInSendingAreDiscardedNotRequeued() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        func claimed(_ state: OutboxJob.State) throws -> OutboxJob {
            var job = try readyJob(outbox)
            _ = try #require(try outbox.claim(job.id))
            job.lastKnownState = state
            try outbox.writeJob(job, in: .sending)
            return job
        }
        let finished = try claimed(.finished)
        let declined = try claimed(.declined)
        // A plain removeItem cut short: job.json gone, items left.
        let halfDeleted = try claimed(.finished)
        try FileManager.default.removeItem(at: outbox.jobURL(halfDeleted.id, in: .sending).appending(path: "job.json"))
        // Unreadable, or of a newer schema: kept, never deleted unread.
        let corrupt = try claimed(.waiting)
        try Data("{".utf8).write(to: outbox.jobURL(corrupt.id, in: .sending).appending(path: "job.json"))
        let waiting = try claimed(.waiting)
        let stopped = try claimed(.stopped)

        let report = outbox.sweepAtLaunch(now: t0)

        #expect(Set(report.discarded) == Set([finished.id, declined.id, halfDeleted.id]))
        #expect(Set(report.requeued) == Set([corrupt.id, waiting.id, stopped.id]))
        #expect(entries(outbox.url(of: .sending)).isEmpty)
        #expect(entries(outbox.directory.appending(path: "trash")).isEmpty)
        #expect(outbox.jobs(in: .ready).jobs.sorted { $0.id.uuidString < $1.id.uuidString }
                == [waiting, stopped].sorted { $0.id.uuidString < $1.id.uuidString })
        #expect(outbox.jobs(in: .ready).unreadable.map(\.folderName) == [corrupt.id.uuidString])
        #expect(outbox.pendingSummary().count == 2)
    }

    @Test func stagingAndTrashCanBeCleanedWithoutTouchingSending() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        // This process's own live job.
        let live = try readyJob(outbox)
        _ = try #require(try outbox.claim(live.id))
        let interrupted = try stageComplete(outbox, now: t0 - 5)
        try outbox.markInterrupted(interrupted.id)
        try stageComplete(outbox, now: t0 - 2 * Outbox.staleStagingAge)
        let fresh = try stageComplete(outbox, now: t0 - 5)
        let trash = outbox.directory.appending(path: "trash")
        try FileManager.default.createDirectory(at: trash.appending(path: "\(UUID().uuidString)-\(UUID().uuidString)"),
                                                withIntermediateDirectories: false)

        #expect(outbox.removeAbandonedStaging(now: t0) == 2)
        outbox.emptyTrash()

        #expect(entries(outbox.url(of: .staging)) == [fresh.id.uuidString])
        #expect(entries(trash).isEmpty)
        #expect(outbox.jobs(in: .sending).jobs == [live])
        #expect(outbox.removeAbandonedStaging(now: t0) == 0)
    }

    @Test func trashHoldingLockedFilesIsEmptied() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let trash = outbox.directory.appending(path: "trash")
        let leftover = trash.appending(path: "\(UUID().uuidString)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: leftover.appending(path: "items/folder"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: leftover.appending(path: "items/locked.pdf"))
        try Data("y".utf8).write(to: leftover.appending(path: "items/folder/append.log"))
        #expect(chflags(leftover.appending(path: "items/locked.pdf").path, UInt32(UF_IMMUTABLE)) == 0)
        #expect(chflags(leftover.appending(path: "items/folder/append.log").path, UInt32(UF_APPEND)) == 0)
        #expect(chflags(leftover.appending(path: "items/folder").path, UInt32(UF_IMMUTABLE)) == 0)

        outbox.emptyTrash()

        #expect(entries(trash).isEmpty)
    }

    @Test func heartbeatKeepsStagingAlive() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let job = try stageComplete(outbox, now: t0 - 2 * Outbox.staleStagingAge)
        try outbox.heartbeat(job.id, at: t0 - 10)
        #expect(outbox.sweepAtLaunch(now: t0).interrupted == 0)
        #expect(entries(outbox.url(of: .staging)) == [job.id.uuidString])
    }
}

@Suite struct AddItemTests {
    @Test func aFileIsClonedWhereTheVolumeCan() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        let source = temp.path("IMG_0001.HEIC")
        let bytes = Data((0..<(256 << 10)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try bytes.write(to: source)

        let name = try outbox.addItem(copying: source, suggestedName: nil, into: id)

        #expect(name == "IMG_0001.HEIC")
        let copy = outbox.itemsURL(id, in: .staging).appending(path: name)
        #expect(try Data(contentsOf: copy) == bytes)
        #expect(inode(copy) != inode(source))
        let canClone = try temp.url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning
        if canClone == true {
            let flags = try #require(extendedFlags(copy))
            #expect(flags & UInt64(EF_MAY_SHARE_BLOCKS) != 0, "the copy should share its blocks with the source")
        }
        // The source is untouched.
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func aDirectoryTreeIsCopiedWithLinksKeptAsLinks() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try temp.write("src/album/a.txt", "a")
        try temp.write("src/album/sub/b.txt", "b")
        try temp.write("src/outside.txt", "outside")
        let photo = Data((0..<(128 << 10)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try photo.write(to: temp.path("src/album/sub/photo.heic"))
        let album = temp.path("src/album")
        let links = ["up": "../outside.txt", "absolute": "/etc/hosts", "dangling": "missing.txt",
                     "sub/sibling": "../a.txt"]
        for (path, target) in links {
            try FileManager.default.createSymbolicLink(atPath: album.appending(path: path).path,
                                                       withDestinationPath: target)
        }

        let name = try outbox.addItem(copying: album, suggestedName: nil, into: id)

        #expect(name == "album")
        let copy = outbox.itemsURL(id, in: .staging).appending(path: "album")
        #expect(fileType(copy) == S_IFDIR)
        #expect(try String(contentsOf: copy.appending(path: "a.txt"), encoding: .utf8) == "a")
        #expect(try String(contentsOf: copy.appending(path: "sub/b.txt"), encoding: .utf8) == "b")
        #expect(try Data(contentsOf: copy.appending(path: "sub/photo.heic")) == photo)
        let canClone = try temp.url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning
        if canClone == true {
            // Files inside a copied folder are cloned too.
            let flags = try #require(extendedFlags(copy.appending(path: "sub/photo.heic")))
            #expect(flags & UInt64(EF_MAY_SHARE_BLOCKS) != 0)
        }
        for (path, target) in links {
            let link = copy.appending(path: path)
            #expect(fileType(link) == S_IFLNK, "\(path) must stay a link")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target)
        }
        // Nothing the links point at was pulled in.
        #expect(entries(outbox.itemsURL(id, in: .staging)) == ["album"])
        #expect(entries(copy) == ["a.txt", "absolute", "dangling", "sub", "up"])
    }

    @Test func namesAreSanitizedAndDeduplicated() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try temp.write("photo.jpg", "1")
        try temp.write("tmp-3B4F.jpeg", "2")
        let photo = temp.path("photo.jpg")

        #expect(try outbox.addItem(copying: photo, suggestedName: nil, into: id) == "photo.jpg")
        #expect(try outbox.addItem(copying: photo, suggestedName: nil, into: id) == "photo (2).jpg")
        #expect(try outbox.addItem(copying: photo, suggestedName: "PHOTO.JPG", into: id) == "PHOTO (3).JPG")
        #expect(try outbox.addItem(copying: photo, suggestedName: "a/b:c.jpg", into: id) == "a_b_c.jpg")
        #expect(try outbox.addItem(copying: photo, suggestedName: "\u{202E}gpj.exe", into: id) == "gpj.exe")
        // An unusable suggestion falls back to the source's own name.
        #expect(try outbox.addItem(copying: temp.path("tmp-3B4F.jpeg"), suggestedName: "..", into: id)
                == "tmp-3B4F.jpeg")
        #expect(entries(outbox.itemsURL(id, in: .staging))
                == ["PHOTO (3).JPG", "a_b_c.jpg", "gpj.exe", "photo (2).jpg", "photo.jpg", "tmp-3B4F.jpeg"])
    }

    @Test func aTopLevelLinkIsRefused() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try temp.write("real.txt", "x")
        let link = temp.path("link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real.txt")

        #expect(throws: OutboxError.unsupportedItem(link.path)) {
            try outbox.addItem(copying: link, suggestedName: nil, into: id)
        }
        #expect(entries(outbox.itemsURL(id, in: .staging)).isEmpty)
    }

    @Test func aMissingSourceFailsCleanly() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        #expect(throws: OutboxError.self) {
            try outbox.addItem(copying: temp.path("gone.mov"), suggestedName: nil, into: id)
        }
        #expect(entries(outbox.itemsURL(id, in: .staging)).isEmpty)
    }

    @Test func hasRoom() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        #expect(outbox.hasRoom(forBytes: 1, keeping: 0))
        #expect(!outbox.hasRoom(forBytes: 1 << 60))
        #expect(!outbox.hasRoom(forBytes: .max))
    }

    @Test func aCloneNeedsOnlyTheReserve() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        try temp.write("video.mov", "x")
        let source = temp.path("video.mov")
        let volumeClones = try temp.url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning
        #expect(outbox.canClone(source) == (volumeClones == true))
        if volumeClones == true {
            // A 2 GB video on a phone with 1.5 GB free, scaled up past any real disk.
            #expect(outbox.hasRoom(forBytes: 1 << 60, copying: source))
            #expect(!outbox.hasRoom(forBytes: 0, copying: source, keeping: 1 << 60))
        }
        // Another volume, or no source at all: the full size is needed.
        #expect(!outbox.canClone(URL(filePath: "/dev/null")))
        #expect(!outbox.hasRoom(forBytes: 1 << 60, copying: URL(filePath: "/dev/null")))
        #expect(!outbox.canClone(temp.path("missing.mov")))
        #expect(!outbox.hasRoom(forBytes: 1 << 60, copying: temp.path("missing.mov")))
    }

    @Test func aBareSuggestedNameKeepsTheSourceExtension() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try temp.write("IMG_0001.HEIC", "1")
        let photo = temp.path("IMG_0001.HEIC")
        #expect(try outbox.addItem(copying: photo, suggestedName: "IMG_0001", into: id) == "IMG_0001.HEIC")
        #expect(try outbox.addItem(copying: photo, suggestedName: "IMG_0001", into: id) == "IMG_0001 (2).HEIC")
    }

    /// The sheet's Send can be tapped while staging runs: a commit then must never catch an item
    /// half copied.
    @Test func anItemAppearsOnlyOnceItsCopyIsComplete() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let album = temp.path("src/album")
        let count = 2000
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        for i in 0..<count { try Data("\(i)".utf8).write(to: album.appending(path: "\(i).txt")) }
        let id = UUID()
        try outbox.stage(id)
        try outbox.writeJob(filesJob(id, [.init(name: "album", bytes: 1)]), in: .staging)

        let added = Mutex<Result<String, any Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let result = Result { try outbox.addItem(copying: album, suggestedName: nil, into: id) }
            added.withLock { $0 = result }
            done.signal()
        }
        // Commit as early as it lets us.
        var committed = false
        while !committed {
            do {
                try outbox.commit(id)
                committed = true
            } catch OutboxError.incomplete(_, _) {
                if case .failure = added.withLock({ $0 }) { break }
            }
        }
        done.wait()

        #expect(committed)
        #expect(try added.withLock { $0 }?.get() == "album")
        #expect(entries(outbox.itemsURL(id, in: .ready).appending(path: "album")).count == count)
        #expect(outbox.jobs(in: .ready).jobs.map(\.id) == [id])
    }

    @Test func concurrentAddsNeverNestOneItemInAnother() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        try temp.write("album/a.txt", "a")
        try temp.write("album/sub/b.txt", "b")
        let album = temp.path("album")
        let id = UUID()
        try outbox.stage(id)

        let results = Mutex<[Result<String, any Error>]>([])
        DispatchQueue.concurrentPerform(iterations: 6) { _ in
            let result = Result { try outbox.addItem(copying: album, suggestedName: nil, into: id) }
            results.withLock { $0.append(result) }
        }

        let all = results.withLock { $0 }
        let names = all.compactMap { try? $0.get() }
        #expect(!names.isEmpty)
        #expect(Set(names).count == names.count)
        for case .failure(let error) in all {
            guard case OutboxError.alreadyExists = error else {
                Issue.record("unexpected \(error)")
                continue
            }
        }
        let items = outbox.itemsURL(id, in: .staging)
        #expect(Set(entries(items)) == Set(names))
        for name in names {
            #expect(entries(items.appending(path: name)) == ["a.txt", "sub"], "\(name) must hold the album only")
        }
        #expect(entries(outbox.jobURL(id, in: .staging).appending(path: Outbox.partialFolderName)).isEmpty)
    }

    /// A source in a folder someone else can write (a third-party File Provider) can be swapped
    /// for a link after it was checked. The app follows a top-level link when it sends.
    @Test func aSourceSwappedForALinkIsNeverStored() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try temp.write("secret.txt", "secret")
        try temp.write("item.txt", "item")
        let source = temp.path("item.txt")
        let other = temp.path("other.txt")
        try FileManager.default.createSymbolicLink(atPath: other.path, withDestinationPath: "secret.txt")

        let stop = Atomic(false)
        let swapper = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            while !stop.load(ordering: .relaxed) {
                _ = renamex_np(source.path, other.path, UInt32(RENAME_SWAP))
            }
            swapper.signal()
        }
        var stored: [String] = []
        for _ in 0..<300 {
            if let name = try? outbox.addItem(copying: source, suggestedName: "item.txt", into: id) {
                stored.append(name)
            }
        }
        stop.store(true, ordering: .relaxed)
        swapper.wait()

        let items = outbox.itemsURL(id, in: .staging)
        for name in entries(items) {
            #expect(fileType(items.appending(path: name)) == S_IFREG, "\(name) must be a regular file")
        }
        #expect(Set(entries(items)) == Set(stored))
        #expect(entries(outbox.jobURL(id, in: .staging).appending(path: Outbox.partialFolderName)).isEmpty)
    }

    /// Finder's "Locked" is copied with the file, and a locked copy cannot be deleted.
    @Test func aLockedSourceIsStoredUnlockedAndCanBeRemoved() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try temp.write("locked.pdf", "x")
        try temp.write("folder/inner.txt", "y")
        try temp.write("folder/sub/append.log", "z")
        let locked = temp.path("locked.pdf")
        let folder = temp.path("folder")
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        #expect(chflags(folder.appending(path: "inner.txt").path, UInt32(UF_IMMUTABLE)) == 0)
        #expect(chflags(folder.appending(path: "sub/append.log").path, UInt32(UF_APPEND)) == 0)

        let file = try outbox.addItem(copying: locked, suggestedName: nil, into: id)
        let tree = try outbox.addItem(copying: folder, suggestedName: nil, into: id)

        let items = outbox.itemsURL(id, in: .staging)
        for path in [file, tree, "\(tree)/inner.txt", "\(tree)/sub", "\(tree)/sub/append.log"] {
            #expect(flags(items.appending(path: path)) & UInt32(UF_IMMUTABLE | UF_APPEND) == 0, "\(path)")
        }
        #expect(try String(contentsOf: items.appending(path: "\(tree)/inner.txt"), encoding: .utf8) == "y")
        // The sources keep their flags.
        #expect(flags(locked) & UInt32(UF_IMMUTABLE) != 0)
        #expect(flags(folder.appending(path: "inner.txt")) & UInt32(UF_IMMUTABLE) != 0)

        #expect(try outbox.remove(id, from: .staging))
        #expect(entries(outbox.directory.appending(path: "trash")).isEmpty)
    }

    /// copyfile applies a folder's own flags before it copies the folder's contents, so a folder
    /// that is itself locked cannot be copied. It must fail cleanly.
    @Test func aLockedFolderFailsCleanly() throws {
        let temp = try TempDir()
        let outbox = try Outbox(root: temp.url)
        let id = UUID()
        try outbox.stage(id)
        try temp.write("folder/inner.txt", "y")
        let folder = temp.path("folder")
        #expect(chflags(folder.path, UInt32(UF_IMMUTABLE)) == 0)

        #expect(throws: OutboxError.self) { try outbox.addItem(copying: folder, suggestedName: nil, into: id) }

        #expect(entries(outbox.itemsURL(id, in: .staging)).isEmpty)
        #expect(entries(outbox.jobURL(id, in: .staging).appending(path: Outbox.partialFolderName)).isEmpty)
    }
}

private func flags(_ url: URL) -> UInt32 {
    var info = stat()
    return lstat(url.path, &info) == 0 ? info.st_flags : 0
}
