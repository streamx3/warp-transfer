// SPDX-License-Identifier: MPL-2.0

import Foundation

/// How the sheet sends a share: by itself, or through the outbox for the app.
public enum ShareRoute: Sendable, Equatable {
    /// A text or a link, sent from the sheet with `DirectNote`.
    case direct(DirectRoute)
    case queue(QueueReason)
}

/// How the sheet sends a share of files: by itself, or through the outbox for the app.
public enum FileShareRoute: Sendable, Equatable {
    /// Sent from the sheet with a short-lived session on the app's ports (18.10 step 2).
    case directFiles(FileRoute)
    case queue(QueueReason)
}

/// Why a share goes through the outbox.
public enum QueueReason: String, Sendable, Equatable {
    /// Photos, videos or files, to be sent by the app (`route`; `routeFiles` decides for files).
    case files
    /// The text goes as "Shared text.txt", which needs an Accept.
    case asFile
    /// "Choose in Warp Transfer".
    case noDevice
    /// The app has not seen the device in a way the sheet can use (`PeerEntry.directRoute`).
    case noRoute
    /// The app has not published its identity yet.
    case noIdentity
    /// The app has not seen the Local Network permission granted.
    case localNetwork
    /// The receiver would take longer than `DirectFileLimits.maxEstimate` to pull it.
    case tooLarge
    /// The app is in front or in its grace period: it sends the share, and the sheet never binds.
    case appReachable
    /// identity.json does not carry the ports of the app's session.
    case noPorts
    /// Another sheet holds the lease.
    case busy
}

public enum ShareRouting {
    /// One path per share, decided once at Send. Pure.
    ///
    /// - Parameters:
    ///   - textOnly: no files were shared (a text or a link alone).
    ///   - peer: the chosen device; nil for "choose in the app".
    public static func route(textOnly: Bool, text: String, peer: PeerEntry?, identity: AppIdentity?) -> ShareRoute {
        guard textOnly else { return .queue(.files) }
        if SharedText.sendsAsFile(text, acceptsText: peer?.acceptsText ?? true) { return .queue(.asFile) }
        guard let peer else { return .queue(.noDevice) }
        guard let route = peer.directRoute else { return .queue(.noRoute) }
        guard let identity else { return .queue(.noIdentity) }
        guard identity.localNetwork == .allowed else { return .queue(.localNetwork) }
        return .direct(route)
    }

    /// One path for a share of files, decided at Send. Pure; read every input fresh.
    ///
    /// From the sheet only if a device is chosen and has a `fileRoute`, the app has published its
    /// identity with Local Network seen allowed and its session's ports, the app is not
    /// reachable, no other sheet holds a live lease, and the estimate fits. Checked in that order,
    /// and the first failure is the reason.
    ///
    /// - Parameters:
    ///   - files: the items staged so far.
    ///   - totalBytes: the share's size, or nil while staging still runs. Then the items staged
    ///     so far are checked, and the caller checks the total with `DirectFileLimits.fits` once
    ///     staging ends, before anything is offered.
    ///   - presence: presence.json; nil (missing, corrupt) means not reachable.
    ///   - lease: sheet-session.json; nil (missing, corrupt) means free.
    ///   - currentBoot: `currentBootID()`, for the lease.
    public static func routeFiles(files: [OutboxJob.File], totalBytes: UInt64?, peer: PeerEntry?,
                                  identity: AppIdentity?, presence: Presence?, lease: SheetLease?,
                                  currentBoot: String?, now: Date) -> FileShareRoute {
        guard let peer else { return .queue(.noDevice) }
        guard let route = peer.fileRoute else { return .queue(.noRoute) }
        guard let identity else { return .queue(.noIdentity) }
        guard identity.localNetwork == .allowed else { return .queue(.localNetwork) }
        guard identity.ports != nil else { return .queue(.noPorts) }
        if presence?.isReachable(now: now) == true { return .queue(.appReachable) }
        if lease?.isLive(now: now, boot: currentBoot) == true { return .queue(.busy) }
        let bytes = totalBytes ?? files.reduce(UInt64(0)) { total, file in
            let (sum, overflow) = total.addingReportingOverflow(file.bytes)
            return overflow ? .max : sum
        }
        guard DirectFileLimits.fits(bytes: bytes) else { return .queue(.tooLarge) }
        return .directFiles(route)
    }
}
