// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit
@testable import SheetSend
@testable import WarpCore

/// A text the device refused from a sender it does not know (2026-12-10, Simulator: the receiver
/// had restarted since it last saw the phone, and `DirectNote` only dials): the sheet sends it
/// from a session of its own, as files go (`FileSend` with a text payload). The staged job stays
/// the sheet's text path's; the call's outcome is `textCall`'s.
extension SheetSendSuites.FileSendTests {
    static let sheetText = "A link from the sheet: https://example.com/a"

    /// Stages a text share, as the sheet does, and returns its job.
    func stageText(_ f: Fixture) throws -> OutboxJob {
        let id = UUID()
        try f.outbox.stage(id)
        let target = OutboxJob.Target(peer: f.receiver.connectID.rawValue, title: "Laptop", address: "127.0.0.1")
        return OutboxJob(id: id, target: target, payload: .text(Self.sheetText), compress: false)
    }

    func notesFromThePhone(_ f: Fixture) async -> [TextNote] {
        await f.receiver.notes.filter { $0.direction == .incoming && $0.peer == f.appID }
    }

    /// The receiver has never seen the phone: a `DirectNote` is refused as from an unknown sender,
    /// and the sheet's session then delivers the text exactly once.
    @Test func aTextToADeviceThatDoesNotKnowThePhoneArrivesOnce() async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try stageText(f)
            let target = DirectNote.Target(address: "127.0.0.1", port: f.receiverPort, authPort: f.receiverPort + 1,
                                           apiVersion: "2", hostname: f.receiverHost)
            await #expect(throws: DirectNoteError.refused(.unknownSender)) {
                try await DirectNote.send(Self.sheetText, as: f.appID, hostname: "phone", to: target,
                                          groupCode: "SheetGroup", timeout: .seconds(4))
            }
            #expect(await notesFromThePhone(f).isEmpty)

            let send = try f.makeSend(job)
            let result = await send.run()
            #expect(await send.textCall.outcome() == .sent)
            #expect(result.reason == .delivered)
            #expect(result.offered)
            try await until("the text arrived") { await !notesFromThePhone(f).isEmpty }
            try await Task.sleep(for: .milliseconds(500))
            let notes = await notesFromThePhone(f)
            #expect(notes.count == 1)
            #expect(notes.first?.text == Self.sheetText)
            // Never held, never the app's: the sheet's text path settles the staged job.
            expectKeptForTheSheet(f, job)
            expectLetGo(f)
        }
    }

    /// Cancel while the session registers: no call, nothing arrives, nothing for the app, and the
    /// ports are free; the call's gate says nothing went out.
    @Test func cancellingATextSessionSendsNothing() async throws {
        try await withFixture(autoAccept: false) { f in
            let job = try stageText(f)
            let box = Box<FileSend>()
            let send = try f.makeSend(job) { options in
                options.onStep = { step in if step == .online { box.current?.cancel() } }
            }
            box.set(send)
            let result = await send.run()
            #expect(result.outcome == .discarded)
            #expect(result.reason == .cancelled)
            #expect(!result.offered)
            let call = await send.textCall.outcome()
            if case .queue(_, let mayHaveArrived) = call {
                #expect(!mayHaveArrived)
            } else {
                Issue.record("the call's outcome is \(call)")
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(await notesFromThePhone(f).isEmpty)
            expectKeptForTheSheet(f, job)
            expectLetGo(f)
        }
    }
}
