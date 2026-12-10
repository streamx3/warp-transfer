// SPDX-License-Identifier: MPL-2.0

import Foundation
import os
import OutboxKit
import WarpCore

/// Sends a text or a link from the sheet, as the app, within a hard time budget. The only file of
/// the extension that uses WarpCore, and only once Send is tapped, so the sheet's launch pays for
/// none of it.
///
/// Whatever happens, it answers within `budget`: a share it cannot confirm goes to the outbox, and
/// one whose call may have reached the device is marked so, so the app never sends it again by
/// itself.
enum DirectSend {
    /// `DirectNote`'s own deadline. It takes about half a second more to close its connections,
    /// which the budget covers.
    static let dialTimeout: Duration = .milliseconds(4500)
    /// Kept back from the budget for that closing, and the least worth dialling with.
    static let closeAllowance: Duration = .seconds(1)
    static let minimumDial: Duration = .seconds(1)
    /// The reason `run` settles with when the device refuses a sender it does not know (it has
    /// restarted since it last saw this one): only a session that registers first can send then.
    static let unknownSender = DirectNoteError.refused(.unknownSender).localizedDescription

    /// `gate`: the caller's, so that its expiry handler can stop the send too (`SendGate.expire`).
    static func run(text: String, identity: AppIdentity, route: DirectRoute, gate: SendGate,
                    budget: Duration = .seconds(6)) async -> SendGate.Outcome {
        let deadline = ContinuousClock.now + budget
        let attempt = Task.detached {
            // Blocking; and before the dial, so a slow Keychain can never start a late one.
            let code = AppGroupCode.read()
            Diagnostics.log.notice("direct: \(code.description, privacy: .public)")
            guard case .code(let groupCode) = code else {
                gate.settle(.queue(reason: code.description, mayHaveArrived: false))
                return
            }
            // A slow Keychain shortens the dial rather than letting the backstop cut it short.
            let left = deadline - .now - closeAllowance
            guard left >= minimumDial else {
                gate.settle(.queue(reason: "out of time before dialling", mayHaveArrived: false))
                return
            }
            guard gate.startDialing() else { return }   // the time ran out first: no dial at all
            // The networks the app may use (Settings ▸ Experimental), the local one by default.
            let allowed = SheetSettings.outsideNetworks(usesDefaultGroupCode: GroupKey(code: groupCode).isInsecureDefault)
            let target = DirectNote.Target(address: route.address, port: route.port, authPort: route.authPort,
                                           apiVersion: "2", hostname: route.hostname,
                                           networkScope: NetworkScope(allowsVPN: allowed.vpn, allowsCarrier: allowed.carrier))
            do throws(DirectNoteError) {
                try await DirectNote.send(text, as: ConnectID(rawValue: identity.connectID), hostname: identity.hostname,
                                          to: target, groupCode: groupCode, timeout: min(dialTimeout, left),
                                          mayStartCall: { gate.startCall() })
                gate.settle(.sent)
            } catch {
                gate.settle(.queue(reason: error.localizedDescription, mayHaveArrived: error.mayHaveArrived))
            }
        }
        let backstop = Task.detached {
            try? await Task.sleep(until: deadline, clock: .continuous)
            gate.expire()
        }
        let outcome = await gate.outcome()
        backstop.cancel()
        // After the backstop: stop the dial, without waiting for it to close.
        attempt.cancel()
        switch outcome {
        case .sent:
            Diagnostics.log.notice("direct: sent")
        case .queue(let reason, let mayHaveArrived):
            Diagnostics.log.notice("direct: not sent (\(reason, privacy: .public)); may have arrived: \(mayHaveArrived, privacy: .public)")
        }
        return outcome
    }
}

/// One side settles a share: the code that saw its outcome, or the expiry handler of its
/// expiring activity. The first to claim wins; the other does nothing.
final class SendSettlement: Sendable {
    private let claimed = OSAllocatedUnfairLock(initialState: false)

    func claim() -> Bool {
        claimed.withLock { claimed in
            defer { claimed = true }
            return !claimed
        }
    }
}
