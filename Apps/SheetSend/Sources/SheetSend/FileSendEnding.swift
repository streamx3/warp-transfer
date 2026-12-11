// SPDX-License-Identifier: MPL-2.0
//
// Part of Warp Transfer, a third-party, Warpinator-compatible app.
// Not affiliated with Linux Mint or the Warpinator developers.

import Foundation
import OutboxKit
import WarpCore

/// How a send of files from the sheet ends: the sheet's last screen, and the notification it
/// leaves for a share the app now has (vault 18.10, step 2, flow step 9). Pure, so that what the
/// user reads follows the job: the notification never says less or more than job.json does, and
/// no screen points at a notification that was not posted.
public enum FileSendEnding {
    /// The notification for a share the sheet left in ready/.
    public enum Notice: Sendable, Equatable {
        /// "Ready to send": nothing went to the device, or the offer could not be followed.
        case ready
        /// The offer was withdrawn before an Accept: the app offers it again by itself.
        case waiting
        /// The pull was cut before every piece went out.
        case notCompleted
        /// Every piece went out, without the device's confirmation (stopped or not).
        case unconfirmed
    }

    /// The sheet's last screen.
    public enum Screen: Sendable, Equatable {
        case sent, declined
        /// Cancel while the device asked: the share is dropped and the sheet closes.
        case closed
        /// Nothing went to the device: the sheet's usual hand-off, as for a share committed at Send.
        case asCommitted
        /// "Saved for <host>. Open Warp Transfer to send."
        case queued
        /// "<host> hasn't accepted yet. Saved in Warp Transfer."
        case notAccepted
        /// "Tap the notification to keep going…": only when one is up.
        case continuedInApp
        case notCompleted, unconfirmed, stopped
        /// The staging folder was marked interrupted, or (tests) nothing was settled.
        case interrupted
        /// The share could not be handed to the app.
        case failed
    }

    /// Which notification the sheet posts for `result`; nil for none: delivered, declined or
    /// dropped, a share the app took over (it announces it), or one that could not be handed to
    /// the app at all. A share that went nowhere (`Screen.asCommitted`) gets `.ready`, as a share
    /// committed at Send does: the expiry handler and a hand-off that cannot wait post it at
    /// once, and the last screen leaves it to the sheet's usual hand-off, which posts it only if
    /// the app is not there to act.
    public static func notice(for result: FileSend.Result) -> Notice? {
        switch result.placement {
        case .handedOff, .committed: break
        case .removed, .restaged, .takenOver, .leftForTakeover, .interrupted, .failed, .abandoned: return nil
        }
        switch result.outcome {
        case .sent, .declined, .discarded:
            return nil
        case .new:
            guard result.offered else { return .ready }
            return withdrawnBeforeAccept(result.reason) ? .waiting : .ready
        case .reached(let allWritten, _):
            // As job.json's lastError (`SheetPolicy`): a stop after every piece went out may
            // still have arrived.
            return allWritten ? .unconfirmed : .notCompleted
        }
    }

    /// The sheet's last screen for `result`. `notified`: a notification for the share is up
    /// (the sheet's or the app's).
    public static func screen(for result: FileSend.Result, notified: Bool) -> Screen {
        switch result.placement {
        case .interrupted, .abandoned: return .interrupted
        case .failed: return .failed
        case .removed, .restaged, .handedOff, .committed, .takenOver, .leftForTakeover: break
        }
        switch result.outcome {
        case .sent:
            return .sent
        case .declined:
            return .declined
        case .discarded:
            return .closed
        case .new where !result.offered:
            return result.placement == .handedOff || result.placement == .committed ? .asCommitted : .queued
        case .new:
            switch result.reason {
            case .handOff(.continueInApp), .handOff(.dismissed):
                return notified ? .continuedInApp : .queued
            case let reason where withdrawnBeforeAccept(reason):
                return .notAccepted
            default:
                // The offer failed, or a pull was refused (the sheet was frozen, or the app took
                // the share over): the device may have accepted, so not "hasn't accepted yet".
                return .queued
            }
        case .reached(let allWritten, let stopped):
            if stopped { return .stopped }
            return allWritten ? .unconfirmed : .notCompleted
        }
    }

    /// What the sheet does next with a send's result, under the owner's rule (2026-12-10): while
    /// the sheet is on screen a share goes from the sheet, never to the app.
    public enum Next: Sendable, Equatable {
        /// Settled as before: sent, declined, dropped, or the app's (`screen(for:notified:)`).
        case ended
        /// Kept, and the user left the sheet (`isLeave`): dropped, or saved for the app if
        /// "Finish in Warp Transfer" is on.
        case left
        /// Never pulled, and the old offer is withdrawn or dead: offered again from the sheet by
        /// itself, after `DirectFileLimits.retryEvery` (`.device`) or `waitForAppEvery` (`.app`).
        case retry(Wait)
        /// The pull reached the receiver (or the reason is not one to retry by itself): offered
        /// again only on the user's Try Again.
        case tryAgain
        /// The pull was cut by the network (`isNetworkCut`): offered again from the sheet by
        /// itself once the local network is up, under a new key, with only the items the receiver
        /// did not have complete (`remainingFiles`). At most `maxAutoResends` times per share;
        /// then Try Again (owner, 2026-12-11).
        case resend
        /// Kept, but the sheet cannot send it at all (no group code, no ports), or the app asked
        /// for its ports while the sheet is still on screen (an iPad with the app in front): to the
        /// app, as before.
        case toApp
    }

    public enum Wait: Sendable, Equatable {
        /// "Looking for <device>…"
        case device
        /// Another sheet holds the ports: "Waiting for Warp Transfer to finish…"
        case app
    }

    /// `Next` for `result`. `left`: the sheet saw its host leave since the send began.
    /// `networkCut`: `isNetworkCut` for the result; `resends`: the automatic resends this share
    /// has had. Pure.
    public static func next(for result: FileSend.Result, left: Bool, networkCut: Bool = false,
                            resends: Int = 0) -> Next {
        guard result.placement == .restaged else { return .ended }
        if left || isLeave(result.reason) { return .left }
        switch result.outcome {
        case .sent, .declined, .discarded:
            return .ended
        case .reached:
            return networkCut && resends < maxAutoResends ? .resend : .tryAgain
        case .new:
            switch result.reason {
            case .unreachable, .notOnline, .offerFailed, .bindFailed, .handOff(.addressChanged),
                 .leaseFailed, .holdFailed:
                return .retry(.device)
            case .busy:
                return .retry(.app)
            case .noGroupCode, .noPorts, .handOff(.networkWanted):
                return .toApp
            default:
                return .tryAgain
            }
        }
    }

    /// The reason says the sheet left the screen: Home, the lock, an app switch, a swipe-down, or
    /// the sheet's time ran out. Not net.wanted: on an iPad the app can come to the front beside a
    /// sheet still on screen; it counts as leaving only with the host's own event (`left`).
    public static func isLeave(_ reason: FileSend.Reason) -> Bool {
        switch reason {
        case .expired, .frozen, .leaseLost: true
        case .handOff(let why):
            switch why {
            case .hostLeft, .resignedActive, .dismissed: true
            case .continueInApp, .addressChanged, .networkWanted: false
            }
        default: false
        }
    }

    // MARK: Resending after a network cut (owner, 2026-12-11)

    /// Automatic resends per share; after that, Try Again.
    public static let maxAutoResends = 3

    /// A stall or a pull failure this long after the local network came back still counts as
    /// the network's.
    public static let networkCutWindow: Duration = .seconds(10)

    /// Bytes that may have been handed to gRPC but not written by the receiver when a pull is
    /// cut: its HTTP/2 stream window plus both TCP buffers. An item counts as complete only once
    /// this much more has gone out after its last byte, so that an item cut short is never
    /// skipped: at worst one completed item is sent again.
    public static let inFlightAllowance: UInt64 = 32 << 20

    /// Whether a pull was cut by the network rather than by a person or the receiver: the
    /// session's address on the way to the receiver went (`HandOff.addressChanged`), or it
    /// stalled or failed while the local network was down or within `networkCutWindow` after
    /// (`networkWasDown`). Never a stop by the user or the receiver, a decline, the host leaving,
    /// a pull every piece of which went out (it may have arrived), or a receiver's own error.
    public static func isNetworkCut(_ result: FileSend.Result, networkWasDown: Bool) -> Bool {
        guard case .reached(allWritten: false, stopped: false) = result.outcome else { return false }
        switch result.reason {
        case .handOff(.addressChanged): return true
        case .stalled: return networkWasDown
        case .pullFailed(let why): return networkWasDown && why != FileSend.receiverStopped
        default: return false
        }
    }

    /// The top-level items to offer again after a cut: those not complete when it came, in order.
    /// Upstream Warpinator removes only the top-level item it was writing when a transfer is cut
    /// and keeps those finished before it (remote.py report_receive_error, transfers.py
    /// clean_current_top_dir_file), so those are not sent again. An item is complete when every
    /// byte of it (of everything in it, for a folder), plus `inFlight`, plus at least one more byte
    /// was pulled: upstream removes the item its last piece named, which is still the finished
    /// one until a piece of the next arrives. So the last item never counts as complete. A receiver
    /// that may keep nothing of a cut transfer (`keepsCompleted` false: older builds of our own apps, or one of
    /// unknown kind) gets every item again. So does a pull that offered zlib (`compressed`): `pulledBytes` counts bytes before
    /// compression, while what is in flight is bounded in bytes on the wire, so no allowance
    /// covers it; upstream removes an existing item before receiving it again
    /// (transfers.py clean_existing_files), and our own receiver replaces the copy a cut of the
    /// same sender kept (`IncomingWriter.replaceable`), so this makes no second copy. Empty when every item
    /// is complete (not reached while the receiver may still be writing the last one): the share
    /// is sent.
    public static func remainingFiles(_ files: [OutboxJob.File], pulledBytes: UInt64, keepsCompleted: Bool,
                                      compressed: Bool = false,
                                      inFlight: UInt64 = inFlightAllowance) -> [OutboxJob.File] {
        guard keepsCompleted, !compressed else { return files }
        var end: UInt64 = 0
        for (index, file) in files.enumerated() {
            end += file.bytes
            let (needed, overflow) = end.addingReportingOverflow(inFlight)
            if overflow || needed >= pulledBytes { return Array(files[index...]) }
        }
        return []
    }

    /// Whether the receiver keeps the top-level items it finished when a transfer is cut. One that
    /// says so (`keepsFinished`: TXT `keeps-finished`, `PeerEntry.keepsFinishedItems`) does: our
    /// own apps since they keep them as upstream does. Older builds of our apps did not:
    /// `IncomingWriter` removed all of a cut transfer. Otherwise only a receiver that states a
    /// non-Apple device type (`DeviceKind`; `kind` is `PeerEntry.kind`, its label) is taken to
    /// behave as upstream; an unknown one (no kind: known only by its address, or from an older
    /// file) may be ours, so it gets every item again.
    public static func receiverKeepsCompletedItems(kind: String?, keepsFinished: Bool = false) -> Bool {
        if keepsFinished { return true }
        guard let kind, !kind.isEmpty else { return false }
        let others = [DeviceKind.linux, .windows, .android].map(\.label)
        return others.contains(kind)
    }

    /// The notification for a share dropped because the sheet closed before it was sent.
    public static func droppedText(device: String) -> (title: String, body: String) {
        ("Not sent to \(device)", "The share sheet closed before it finished. Keep it open until it's sent.")
    }

    /// The offer was out and nothing was pulled when the sheet gave the share to the app: the
    /// device has not accepted (yet).
    static func withdrawnBeforeAccept(_ reason: FileSend.Reason) -> Bool {
        switch reason {
        case .handOff, .expired: true
        default: false
        }
    }

    /// The notification's title and body. `summary` is "Photo", "3 photos", "report.pdf"…;
    /// `items` how many files the share has.
    public static func text(for notice: Notice, summary: String, items: Int, device: String,
                            appName: String) -> (title: String, body: String) {
        switch notice {
        case .ready:
            ("Ready to send", "\(summary) to \(device). Tap to send.")
        case .waiting:
            ("Ready to send", "Waiting for \(device). Tap to send \(inSentence(summary)) from \(appName).")
        case .notCompleted:
            ("Not sent completely",
             "\(summary) \(items > 1 ? "weren't" : "wasn't") sent completely to \(device). Tap to send again.")
        case .unconfirmed:
            ("Not confirmed", "Not confirmed by \(device); \(inSentence(summary)) may have arrived. Tap to send again.")
        }
    }

    /// "Photo" reads "the photo" inside a sentence; "3 photos" and "report.pdf" stay as they are.
    public static func inSentence(_ summary: String) -> String {
        switch summary {
        case "Photo", "Video", "File": "the " + summary.lowercased()
        default: summary
        }
    }
}
