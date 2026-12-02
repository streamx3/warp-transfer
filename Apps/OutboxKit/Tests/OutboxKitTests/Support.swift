// SPDX-License-Identifier: MPL-2.0

import Darwin
import Dispatch
import Foundation
import Synchronization
@testable import OutboxKit

/// A temporary directory per test, deleted afterwards.
final class TempDir: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "outboxkit-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? Outbox.removeTree(url) }

    func path(_ relative: String) -> URL { url.appending(path: relative) }

    func write(_ relative: String, _ text: String) throws {
        let file = path(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
}

/// A whole second, so dates survive the ISO 8601 round trip unchanged.
let t0 = Date(timeIntervalSince1970: 1_800_000_000)

func filesJob(_ id: UUID = UUID(), _ files: [OutboxJob.File] = [], state: OutboxJob.State = .new,
              createdAt: Date = t0) -> OutboxJob {
    OutboxJob(id: id, createdAt: createdAt, payload: .files(files), compress: false, lastKnownState: state)
}

/// Stages a complete job: its items (each file holds its own name) and its job.json.
@discardableResult
func stageComplete(_ outbox: Outbox, id: UUID = UUID(), names: [String] = ["a.txt"],
                   state: OutboxJob.State = .new, now: Date = .now) throws -> OutboxJob {
    try outbox.stage(id, now: now)
    var files: [OutboxJob.File] = []
    for name in names {
        let data = Data(name.utf8)
        try data.write(to: outbox.itemsURL(id, in: .staging).appending(path: name))
        files.append(.init(name: name, bytes: UInt64(data.count)))
    }
    let job = filesJob(id, files, state: state)
    try outbox.writeJob(job, in: .staging)
    return job
}

/// Commits a staged job, leaving it in ready/.
@discardableResult
func readyJob(_ outbox: Outbox, names: [String] = ["a.txt"], state: OutboxJob.State = .new) throws -> OutboxJob {
    let job = try stageComplete(outbox, names: names, state: state)
    try outbox.commit(job.id)
    return job
}

func entries(_ folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
}

func inode(_ url: URL) -> ino_t? {
    var info = stat()
    return lstat(url.path, &info) == 0 ? info.st_ino : nil
}

func fileType(_ url: URL) -> mode_t? {
    var info = stat()
    return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
}

/// The APFS extended flags of a file (`ATTR_CMNEXT_EXT_FLAGS`), or nil where unsupported.
func extendedFlags(_ url: URL) -> UInt64? {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
    var buffer = [UInt8](repeating: 0, count: 64)
    let status = buffer.withUnsafeMutableBytes {
        getattrlist(url.path, &request, $0.baseAddress, $0.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW))
    }
    guard status == 0 else { return nil }
    // A u_int32_t length, then the u_int64_t flags.
    return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
}

/// Lets threads start a round together.
final class SpinBarrier: Sendable {
    private let arrived = Atomic<Int>(0)

    func meet(round: Int, parties: Int) {
        arrived.add(1, ordering: .acquiringAndReleasing)
        var spins = 0
        while arrived.load(ordering: .acquiring) < parties * (round + 1) {
            spins += 1
            // More threads than cores: let the other party run rather than spin out a time slice.
            if spins % 4096 == 0 { sched_yield() }
        }
    }
}

/// Runs `first(round)` and `second(round)` on two threads of their own, `rounds` times. Both
/// meet at a barrier before each round; then one side, chosen at random, waits a random time up
/// to `spread` before its call. So the race is real every round, and both orders happen even
/// when one call takes much longer than the other.
func race(rounds: Int, spread: Duration, _ first: @escaping @Sendable (Int) -> Void,
          _ second: @escaping @Sendable (Int) -> Void) {
    let delays: [(side: Int, delay: Duration)] = (0..<rounds).map { _ in
        (Int.random(in: 0...1), spread * Double.random(in: 0...1))
    }
    let barrier = SpinBarrier()
    let done = DispatchGroup()
    for side in 0..<2 {
        done.enter()
        Thread {
            for round in 0..<rounds {
                barrier.meet(round: round, parties: 2)
                if delays[round].side == side {
                    let until = ContinuousClock.now + delays[round].delay
                    while ContinuousClock.now < until {}
                }
                side == 0 ? first(round) : second(round)
            }
            done.leave()
        }.start()
    }
    done.wait()
}

/// The median time of `body`, run `count` times one after another.
func medianTime(_ count: Int = 15, _ body: () throws -> Void) rethrows -> Duration {
    var times: [Duration] = []
    for _ in 0..<count {
        let start = ContinuousClock.now
        try body()
        times.append(ContinuousClock.now - start)
    }
    return times.sorted()[count / 2]
}

/// Denies (or allows again) adding files to the folder `url`, with an ACL: unlike a read-only
/// mode, the folder itself can still be moved, so a test can fail a write without stopping a move.
/// `permission` "add_subdirectory" instead stops folders from being moved into it.
func denyAddingFiles(_ url: URL, _ deny: Bool = true, permission: String = "add_file") throws {
    let chmod = Process()
    chmod.executableURL = URL(filePath: "/bin/chmod")
    chmod.arguments = [deny ? "+a" : "-a", "everyone deny \(permission)", url.path]
    try chmod.run()
    chmod.waitUntilExit()
    guard chmod.terminationStatus == 0 else { throw OutboxError.posix(operation: "chmod", path: url.path, code: EPERM) }
}
