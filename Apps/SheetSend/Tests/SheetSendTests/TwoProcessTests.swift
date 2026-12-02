// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization
import Testing
@testable import OutboxKit
@testable import SheetSend
@testable import WarpCore

extension SheetSendSuites {
    /// Design test 10 (vault 18.10, step 2): a "sheet" and an "app" under one ConnectID and one pair
    /// of ports, sharing an App Group root, and our own receiver, which saves a second copy of a name
    /// as "name (1)". The sheet is killed at each of steps 3-9 (it stops renewing its lease, its
    /// sockets close as the kernel closes a dead process's, and it settles nothing), then the app
    /// takes the job over (`takeOverSheetJobs`) and sends what `ReofferPolicy` lets it send by itself.
    /// With the receiver accepting by itself and asking (where every waiting row is accepted, the one
    /// the sheet left included), the receiver must end with one copy, or none and a job that waits
    /// for a tap; never two.
    @Suite struct TwoProcessTests {
        static let steps: [FileSend.Step] = [.held, .bound, .online, .offering, .offered, .pulling, .settling]

        @Test(arguments: steps, [true, false])
        func aKilledSheetIsTakenOverAndSentOnce(killedAt step: FileSend.Step, autoAccept: Bool) async throws {
            let f = try await Fixture(autoAccept: autoAccept)
            do {
                try await run(f, killedAt: step, autoAccept: autoAccept)
            } catch {
                await f.cleanUp()
                throw error
            }
            await f.cleanUp()
        }

        private func run(_ f: Fixture, killedAt step: FileSend.Step, autoAccept: Bool) async throws {
            // Slow enough that a kill on the first piece cuts the pull.
            await f.receiver.setAfterPieceForSheetTest { try await Task.sleep(for: .milliseconds(100)) }
            let job = try f.stage([("photo.bin", 3_000_000)])
            let box = Box<FileSend>()
            let killed = Counter()
            let send = try f.makeSend(job) { options in
                options.onStep = { reached in
                    guard reached == step, let send = box.current else { return }
                    // Counted first: the kill wakes `run`, which may return before this hook does.
                    killed.add()
                    send.killForTest()
                }
            }
            box.set(send)
            // A laptop that asks needs an Accept to get as far as the pull.
            let acceptor = Task {
                guard !autoAccept, step == .pulling || step == .settling else { return }
                while !Task.isCancelled, killed.value == 0 {
                    for row in await f.waitingRows() { await f.receiver.accept(row.id) }
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            let result = await send.run()
            acceptor.cancel()
            #expect(killed.value == 1, "never reached \(step.rawValue)")
            #expect(result.placement == .abandoned)
            // The kernel closed its sockets: the app can bind at once.
            #expect(TestPorts.canBind(f.port) && TestPorts.canBind(f.port + 1))
            // The sheet held the job and settled nothing: it is still in sheet/, under a lease that
            // is no longer renewed, and the app keeps its hands off it for 30 s.
            #expect(f.outbox.place(of: job.id) == .sheet)
            #expect(f.appTakesOver(after: 5).kept == [job.id])
            try await until("the laptop's pull ended") {
                await f.incoming().allSatisfy { $0.state != .transferring && $0.state != .calculating }
            }

            let report = f.appTakesOver(after: 31)
            let taken = try #require(report.takenOver.first { $0.id == job.id }, "not taken over: \(report)")
            let decisions = try await f.appDrains(acceptAll: !autoAccept)
            let decision = try #require(decisions[job.id])
            try await until("the laptop settled") {
                await f.incoming().allSatisfy { $0.state != .transferring && $0.state != .calculating }
            }
            try await Task.sleep(for: .milliseconds(300))

            let copies = f.received()
            #expect(copies.count <= 1, "two copies after a kill at \(step.rawValue): \(copies)")
            switch decision {
            case .offer(let key):
                // Nothing was pulled from the sheet: the app's offer, under a new key, is the one copy.
                #expect(key == nil)
                #expect(!taken.reachedTransfer)
                #expect(taken.lastKnownState == .new)
                #expect(copies == ["photo.bin"])
                #expect(f.receivedIntact("photo.bin"))
            case .waitForTap:
                // The receiver started pulling from the sheet: one copy or none, and a job that goes
                // again only on a tap.
                #expect(taken.reachedTransfer)
                if let copy = copies.first { #expect(copy == "photo.bin" && f.receivedIntact(copy)) }
                #expect(try f.outbox.readJob(job.id, in: .ready).reachedTransfer)
            default:
                Issue.record("unexpected decision \(decision) for \(taken)")
            }
            // Steps before the offer never reach the receiver from the sheet.
            if [.held, .bound, .online].contains(step) {
                #expect(decision == .offer(reuseKey: nil))
            }
        }
    }
}
