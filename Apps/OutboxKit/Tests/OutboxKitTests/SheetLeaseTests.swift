// SPDX-License-Identifier: MPL-2.0

import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OutboxKit

@Suite struct SheetLeaseTests {
    let boot = "BOOT-A"

    func lease(_ job: UUID = UUID(), at date: Date = t0, boot: String? = nil, pid: Int32 = 100,
               stage: SheetLease.Stage = .connecting) -> SheetLease {
        SheetLease(job: job, stage: stage, renewedAt: date, boot: boot ?? self.boot, pid: pid)
    }

    @Test func fileShapeAndRoundTrip() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        let id = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let held = SheetLease(job: id, stage: .pulling, bytes: 62, total: 100, renewedAt: t0 + 0.9, boot: boot, pid: 77)
        #expect(try file.acquire(held, now: t0) == .acquired)
        #expect(file.read() == held)
        #expect(held.renewedAt == t0)
        #expect(held.progress == 0.62)
        let json = String(decoding: try Data(contentsOf: file.url), as: UTF8.self)
        #expect(json == #"{"boot":"BOOT-A","bytes":62,"job":"00000000-0000-4000-8000-000000000001","pid":77,"#
            + #""renewedAt":"2027-01-15T08:00:00Z","stage":"pulling","total":100,"v":1}"#)
        #expect(entries(temp.url) == [SheetLeaseFile.fileName])   // no temporary left
    }

    @Test func liveOrStaleByTime() {
        let held = lease()
        #expect(held.isLive(now: t0, boot: boot))
        #expect(held.isLive(now: t0 + 5.9, boot: boot))
        #expect(!held.isLive(now: t0 + 6, boot: boot))
        #expect(!held.isAbandoned(now: t0 + 29.9, boot: boot))
        #expect(held.isAbandoned(now: t0 + 30, boot: boot))
        // A clock set back makes the lease look renewed in the future: stale beyond the same
        // windows, so a dead lease cannot hold the ports for as long as the jump.
        #expect(held.isLive(now: t0 - 5, boot: boot))
        #expect(!held.isLive(now: t0 - 6, boot: boot))
        #expect(held.isAbandoned(now: t0 - 30, boot: boot))
    }

    @Test func liveOrStaleByBoot() {
        let held = lease()
        #expect(!held.isLive(now: t0, boot: "BOOT-B"))
        #expect(held.isAbandoned(now: t0, boot: "BOOT-B"))
        // An unknown boot on either side: time alone decides.
        #expect(held.isLive(now: t0, boot: nil))
        #expect(held.isLive(now: t0, boot: ""))
        #expect(lease(boot: "").isLive(now: t0, boot: boot))
        #expect(!held.isAbandoned(now: t0, boot: nil))
    }

    @Test func aLiveLeaseKeepsAnotherSheetOut() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        let first = lease(pid: 1)
        #expect(try file.acquire(first, now: t0) == .acquired)
        #expect(try file.acquire(lease(pid: 2), now: t0 + 5) == .busy(first))
        #expect(file.read() == first)
        #expect(file.isLive(now: t0 + 5, boot: boot))
        // Acquiring what it already holds is fine.
        #expect(try file.acquire(first, now: t0 + 1) == .acquired)
        #expect(entries(temp.url) == [SheetLeaseFile.fileName])
    }

    @Test func aStaleLeaseIsReplaced() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        _ = try file.acquire(lease(pid: 1), now: t0)
        let next = lease(at: t0 + 6, pid: 2)
        #expect(try file.acquire(next, now: t0 + 6) == .acquired)
        #expect(file.read() == next)
        // From another boot: replaced at once.
        let rebooted = lease(at: t0 + 7, boot: "BOOT-B", pid: 3)
        #expect(try file.acquire(rebooted, now: t0 + 7) == .acquired)
        #expect(file.read() == rebooted)
        #expect(entries(temp.url) == [SheetLeaseFile.fileName])
    }

    /// Corrupt (or of a newer schema): not live for the sheet, which acquires over it, and absent
    /// for the app, which may start its session and take jobs over.
    @Test func aCorruptLease() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        for corrupt in [#"{"v":1,"pid":"#, #"{"v":2,"pid":1,"boot":"BOOT-A","job":"00000000-0000-4000-8000-000000000001","stage":"waiting","bytes":0,"total":0,"renewedAt":"2027-01-15T08:00:00Z"}"#] {
            try Data(corrupt.utf8).write(to: file.url)
            #expect(file.read() == nil)
            #expect(!file.isLive(now: t0, boot: boot))
            #expect(!SheetPolicy.isHeld(UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, lease: file.read(),
                                        currentBoot: boot, now: t0))
            let mine = lease()
            #expect(try file.acquire(mine, now: t0) == .acquired)
            #expect(file.read() == mine)
            try file.release(mine, now: t0)
        }
    }

    @Test func anUnknownStageReadsAsOther() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        let json = #"{"v":1,"pid":1,"boot":"BOOT-A","job":"00000000-0000-4000-8000-000000000001","stage":"teleporting","#
            + #""bytes":0,"total":0,"renewedAt":"2027-01-15T08:00:00Z"}"#
        try Data(json.utf8).write(to: file.url)
        #expect(file.read()?.stage == .other)
    }

    /// Two sheets acquire at once, from no lease or from a stale one: exactly one wins, and each
    /// side wins some rounds. Times are fixed, so a slow machine cannot make a lease go stale.
    @Test func twoAcquiresGiveOneWinner() throws {
        let temp = try TempDir()
        let rounds = 300
        let files = try (0..<rounds).map { round -> SheetLeaseFile in
            let root = temp.path("round-\(round)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = SheetLeaseFile(root: root)
            // Every other round starts from a stale lease left by a dead sheet.
            if round % 2 == 1 { try JSONFile.encoder().encode(lease(at: t0 - 60, pid: 9)).write(to: file.url) }
            return file
        }
        let contenders = (0..<rounds).map { _ in [lease(at: t0, boot: "", pid: 1), lease(at: t0, boot: "", pid: 2)] }
        let spare = SheetLeaseFile(root: temp.url)
        let probe = lease(at: t0, pid: 3)
        let spread = try medianTime { _ = try spare.acquire(probe, now: t0); try spare.release(probe, now: t0) } * 2
        let won = Mutex([[Bool]](repeating: [false, false], count: rounds))
        let failures = Mutex<[String]>([])
        let attempt: @Sendable (Int, Int) -> Void = { round, side in
            do {
                if try files[round].acquire(contenders[round][side], now: t0) == .acquired {
                    won.withLock { $0[round][side] = true }
                }
            } catch {
                failures.withLock { $0.append(String(describing: error)) }
            }
        }
        race(rounds: rounds, spread: spread, { attempt($0, 0) }, { attempt($0, 1) })

        #expect(failures.withLock { $0 }.isEmpty)
        let results = won.withLock { $0 }
        for round in 0..<rounds {
            #expect(results[round].filter { $0 }.count == 1, "round \(round)")
            let winner = results[round][0] ? 0 : 1
            #expect(files[round].read() == contenders[round][winner], "round \(round)")
            #expect(entries(temp.path("round-\(round)")) == [SheetLeaseFile.fileName], "round \(round)")
        }
        let firstWon = results.filter { $0[0] }.count
        #expect(firstWon > 0 && firstWon < rounds, "the first side won \(firstWon) of \(rounds)")
    }

    @Test func renewKeepsItsOwnAndOnlyItsOwn() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        var mine = lease(pid: 1)
        _ = try file.acquire(mine, now: t0)
        mine.stage = .pulling
        mine.bytes = 10
        mine.total = 20
        mine.renewedAt = t0 + 2
        #expect(try file.renew(mine))
        #expect(file.read() == mine)

        // Frozen past the live window: another sheet took the lease. Renewing must not take it back.
        let other = lease(at: t0 + 9, pid: 2)
        #expect(try file.acquire(other, now: t0 + 9) == .acquired)
        mine.renewedAt = t0 + 10
        #expect(try file.renew(mine) == false)
        #expect(file.read() == other)

        // Released: nothing to renew, and the released record stays.
        #expect(try file.release(other, now: t0 + 11))
        let released = file.read()
        #expect(try file.renew(mine) == false)
        #expect(file.read() == released)
        #expect(entries(temp.url) == [SheetLeaseFile.fileName])
    }

    @Test func releaseReplacesOnlyItsOwn() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        #expect(try file.release(lease(), now: t0) == false)
        #expect(file.read() == nil)
        let held = lease()
        _ = try file.acquire(held, now: t0)
        #expect(try file.release(lease(held.job, pid: 7), now: t0) == false)   // same job, another sheet
        #expect(try file.release(lease(pid: held.pid), now: t0) == false)       // another job
        #expect(file.read() == held)
        #expect(try file.release(held, now: t0 + 3))
        #expect(file.read()?.stage == .released)
        #expect(entries(temp.url) == [SheetLeaseFile.fileName])
    }

    /// The app's 2 min rules need the time a sheet ended, so a release leaves a record dated then,
    /// which holds nothing: not live, its job free for the takeover, the lease free to acquire.
    @Test func aReleasedLeaseHoldsNothingButShowsWhenTheSheetEnded() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        let held = lease(stage: .pulling)
        _ = try file.acquire(held, now: t0)
        #expect(try file.release(held, now: t0 + 3.5))
        let released = try #require(file.read())
        #expect(released.stage == .released && released.job == held.job && released.renewedAt == t0 + 3)
        #expect(!released.isLive(now: t0 + 3, boot: boot))
        #expect(!file.isLive(now: t0 + 3, boot: boot))
        #expect(released.isAbandoned(now: t0 + 3, boot: boot))
        #expect(!SheetPolicy.isHeld(held.job, lease: released, currentBoot: boot, now: t0 + 3))
        // A late renew by the same sheet does not bring it back.
        #expect(try file.renew(held) == false)
        #expect(file.read() == released)
        // The same sheet acquiring again gets a live lease, not its released record.
        #expect(try file.acquire(held, now: t0 + 4) == .acquired)
        #expect(file.read() == held)
        #expect(try file.release(held, now: t0 + 5))
        let next = lease(at: t0 + 5, pid: 2)
        #expect(try file.acquire(next, now: t0 + 5) == .acquired)
        #expect(file.read() == next)
        #expect(entries(temp.url) == [SheetLeaseFile.fileName])
    }

    /// Another sheet's release never moves the holder's lease, not even for a moment: the file is
    /// never missing, and every renew succeeds.
    @Test func releaseNeverDisturbsAnotherSheetsLease() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        let holder = lease(at: .now, pid: 1)
        #expect(try file.acquire(holder) == .acquired)
        let stop = Atomic<Bool>(false)
        let lost = Atomic<Int>(0)
        let done = DispatchGroup()
        for side in 0..<2 {
            done.enter()
            Thread {
                let other = lease(at: .now, pid: 2)
                while !stop.load(ordering: .relaxed) {
                    if side == 0 {
                        if (try? file.renew(holder)) != true { lost.add(1, ordering: .relaxed) }
                    } else {
                        _ = try? file.release(other)
                    }
                }
                done.leave()
            }.start()
        }
        var missing = 0
        let until = ContinuousClock.now + .milliseconds(300)
        while ContinuousClock.now < until {
            if access(file.url.path, F_OK) != 0 { missing += 1 }
        }
        stop.store(true, ordering: .relaxed)
        done.wait()
        #expect(missing == 0)
        #expect(lost.load(ordering: .relaxed) == 0)
        #expect(file.read() == holder)
    }

    /// A lease missing for a moment, as while an acquire checks it aside: renew and read look
    /// again rather than give up.
    @Test func renewAndReadWaitOutABriefAbsence() throws {
        let temp = try TempDir()
        var file = SheetLeaseFile(root: temp.url)
        let held = lease()
        _ = try file.acquire(held, now: t0)
        let aside = temp.path(".\(SheetLeaseFile.fileName).\(UUID().uuidString).aside")
        let url = file.url
        let pauses = Atomic<Int>(0)
        file.pause = {
            pauses.add(1, ordering: .relaxed)
            _ = rename(aside.path, url.path)
        }
        #expect(rename(file.url.path, aside.path) == 0)
        #expect(file.read() == held)
        #expect(rename(file.url.path, aside.path) == 0)
        #expect(try file.renew(held))
        #expect(file.read() == held)
        #expect(pauses.load(ordering: .relaxed) == 2)

        // Really gone: renew gives up after its retries; a read with no check in progress at once.
        file.pause = { pauses.add(1, ordering: .relaxed) }
        try FileManager.default.removeItem(at: file.url)
        #expect(file.read() == nil)
        #expect(pauses.load(ordering: .relaxed) == 2)
        #expect(try file.renew(held) == false)
    }

    /// An acquire found the lease stale, but its holder renewed it just before the acquire moved
    /// it aside, and meanwhile a third sheet took the empty place. The renewed lease wins: it goes
    /// back, and the newcomer finds out at its first renew.
    @Test func aLeaseThatTurnsLiveWinsOverANewcomer() throws {
        let temp = try TempDir()
        var file = SheetLeaseFile(root: temp.url)
        let holder = lease(at: t0, pid: 1)
        _ = try file.acquire(holder, now: t0)
        let renewed = SheetLease(job: holder.job, renewedAt: t0 + 9, boot: boot, pid: holder.pid)
        let newcomer = lease(at: t0 + 10, pid: 3)
        let url = file.url
        let once = Atomic<Bool>(false)
        file.afterAside = { aside in
            guard !once.exchange(true, ordering: .relaxed) else { return }
            try? JSONFile.encoder().encode(renewed).write(to: aside)
            try? JSONFile.encoder().encode(newcomer).write(to: url, options: .withoutOverwriting)
        }
        #expect(try file.acquire(lease(at: t0 + 10, pid: 2), now: t0 + 10) == .busy(renewed))
        #expect(file.read() == renewed)
        #expect(try file.renew(newcomer) == false)
        #expect(file.read() == renewed)
        #expect(entries(temp.url) == [SheetLeaseFile.fileName])
    }

    @Test func leftoversOfAKilledSheetAreRemoved() throws {
        let temp = try TempDir()
        let file = SheetLeaseFile(root: temp.url)
        let old = ".\(SheetLeaseFile.fileName).\(UUID().uuidString).tmp"
        let oldAside = ".\(SheetLeaseFile.fileName).\(UUID().uuidString).aside"
        let fresh = ".\(SheetLeaseFile.fileName).\(UUID().uuidString).tmp"
        for name in [old, oldAside, fresh] { try temp.write(name, "{}") }
        for name in [old, oldAside] {
            try FileManager.default.setAttributes([.modificationDate: Date.now - 2 * 3600], ofItemAtPath: temp.path(name).path)
        }
        _ = try file.acquire(lease(at: .now))
        #expect(Set(entries(temp.url)) == [SheetLeaseFile.fileName, fresh])
    }
}
