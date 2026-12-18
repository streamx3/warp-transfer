// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore
#if os(iOS)
import OutboxKit
#endif
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Presentation helpers for the core's value types.

extension UInt64 {
    var byteCount: String { Int64(clamping: self).formatted(.byteCount(style: .file)) }
}

extension PeerState {
    var label: String {
        switch self {
        case .online: "Online"
        case .connecting: "Connecting…"
        case .awaitingDuplex: "Waiting for it to connect back…"
        case .unreachable: "Unreachable"
        case .wrongGroupCode: "Different group code"
        case .offline: "Offline"
        }
    }

    var symbol: String {
        switch self {
        case .online: "checkmark.circle.fill"
        case .connecting: "arrow.triangle.2.circlepath"
        case .awaitingDuplex: "arrow.left.arrow.right"
        case .unreachable: "exclamationmark.triangle.fill"
        case .wrongGroupCode: "lock.slash.fill"
        case .offline: "moon.zzz"
        }
    }

    var tint: Color {
        switch self {
        case .online: .green
        case .connecting, .awaitingDuplex: .orange
        case .unreachable, .wrongGroupCode: .red
        case .offline: .secondary
        }
    }

    /// Longer explanation, when there is one.
    var detail: String? {
        switch self {
        case .unreachable(let reason): reason.isEmpty ? "Retrying in the background." : reason
        case .wrongGroupCode: "This device uses a different group code. Both devices need the same code to connect."
        case .awaitingDuplex: "Connected to it; waiting for it to connect to this device too. A firewall on this device can cause this."
        default: nil
        }
    }

    var sortRank: Int {
        switch self {
        case .online: 0
        case .awaitingDuplex: 1
        case .connecting: 2
        case .unreachable: 3
        case .wrongGroupCode: 4
        case .offline: 5
        }
    }

    /// Discovered but failing to connect: the pattern a denied Local Network permission produces.
    var isStruggling: Bool {
        switch self {
        case .connecting, .unreachable: true
        default: false
        }
    }

    /// We managed to talk to it, so the local network itself works.
    var isReachable: Bool {
        switch self {
        case .online, .awaitingDuplex: true
        default: false
        }
    }
}

extension TransferState {
    var canRetry: Bool {
        switch self {
        case .failed, .stoppedBySender, .stoppedByReceiver: true
        default: false
        }
    }
}

extension TransferSnapshot {
    var isIncomingOffer: Bool { direction == .incoming && state == .waitingForPermission }

    var stateLabel: String {
        let incoming = direction == .incoming
        switch state {
        case .calculating: return "Preparing…"
        case .waitingForPermission: return incoming ? "Waiting for you" : "Waiting for approval"
        case .transferring: return incoming ? "Receiving…" : "Sending…"
        case .finished: return incoming ? "Received" : "Sent"
        case .finishedWithWarning: return incoming ? "Received, with a warning" : "Sent, with a warning"
        case .cancelledBySender: return incoming ? "Withdrawn by sender" : "Cancelled"
        case .cancelledByReceiver: return "Declined"
        case .stoppedBySender: return incoming ? "Stopped by sender" : "Stopped"
        case .stoppedByReceiver: return incoming ? "Stopped" : "Stopped by receiver"
        case .failed: return "Failed"
        }
    }

    var stateTint: Color {
        switch state {
        case .finished: .green
        case .finishedWithWarning: .orange
        case .failed: .red
        case .waitingForPermission where direction == .incoming: .accentColor
        default: .secondary
        }
    }

    /// "1.2 GB · 3 items · 14:05"
    var summaryLine: String {
        var parts = [totalBytes.byteCount]
        if itemCount > 1 { parts.append("\(itemCount) items") }
        parts.append(startedAt.formatted(date: .omitted, time: .shortened))
        return parts.joined(separator: " · ")
    }

    /// "120 MB of 1.2 GB · 48 MB/s · 23s left"
    var progressLine: String {
        var parts = ["\(bytesTransferred.byteCount) of \(totalBytes.byteCount)"]
        if bytesPerSecond > 0 {
            parts.append("\(Int64(bytesPerSecond).formatted(.byteCount(style: .file)))/s")
            if totalBytes > bytesTransferred {
                let seconds = Double(totalBytes - bytesTransferred) / bytesPerSecond
                if seconds.isFinite, seconds < 86_400 * 7 {
                    let left = Duration.seconds(seconds.rounded(.up)).formatted(
                        .units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
                    parts.append("\(left) left")
                }
            }
        }
        return parts.joined(separator: " · ")
    }
}

enum Platform {
    static var localNetworkSettingsPath: String {
        #if os(macOS)
        "System Settings › Privacy & Security › Local Network"
        #else
        "Settings › Privacy & Security › Local Network"
        #endif
    }

    static func copyToPasteboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Warp Transfer"
    }

    /// Where finished transfers add their throughput (`LinkHistory`, owner 2026-12-18): on iOS in
    /// the App Group, where the share sheet adds its own and reads them for its estimate; on macOS
    /// in the app's container.
    static let linkHistoryURL: URL? = {
        #if os(iOS)
        return (try? AppGroup.root())?.appending(path: LinkHistory.fileName)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "WarpTransfer", directoryHint: .isDirectory)
            .appending(path: LinkHistory.fileName)
        #endif
    }()

    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(short) (\(build))"
    }
}
