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
    /// The app is in front or in its grace period: it sends the share, and the sheet never binds.
    /// One in its grace period is asked to leave first (`asksAppToLeave`).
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
    /// reachable, and no other sheet holds a live lease. Checked in that order, and the first
    /// failure is the reason. There is no size limit (owner, 2026-12-10): a large share goes from
    /// the sheet too, which asks the user to keep it open.
    ///
    /// - Parameters:
    ///   - files: the items staged so far. Not used for the route since there is no size limit.
    ///   - totalBytes: the share's size, or nil while staging still runs. Not used either.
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
        return .directFiles(route)
    }

    /// What the sheet does, while it is on screen, with a share that `route` or `routeFiles` did not
    /// send at once (owner's rule, 2026-12-10: a share goes from the sheet; the app only for what
    /// the sheet cannot handle). Pure.
    ///
    /// - Parameters:
    ///   - chosen: a device is chosen (not "Choose in Warp Transfer").
    ///   - appPhase: presence.json's phase when the app is reachable, else nil.
    public static func sheetAction(for reason: QueueReason, chosen: Bool, appPhase: Presence.Phase?) -> SheetAction {
        guard chosen else { return .toApp }
        switch reason {
        case .asFile: return .sendAsFile
        case .noRoute: return .lookForDevice
        case .busy: return .waitForApp
        case .appReachable: return appPhase == .grace ? .waitForApp : .toApp
        case .files, .noDevice, .noIdentity, .localNetwork, .noPorts: return .toApp
        }
    }

    /// Whether the sheet asks the app to leave the network (`OutboxSignal.sheetWantsNetwork`), then
    /// decides again: the app, in its grace period, is all that keeps the share from going from
    /// the sheet. Never an app in front (an iPad in Split View): it is not pushed off the network.
    /// Pure.
    ///
    /// - Parameters:
    ///   - route: `routeFiles` with presence.json as read.
    ///   - presence: presence.json as read.
    ///   - routeWithoutApp: `routeFiles` with the same inputs but no presence, as once the app has
    ///     left. Nothing is asked if the share would not go from the sheet then either (another
    ///     sheet's lease).
    ///   - hostActive: the share sheet's host is active (`HostWatch.mayStartFileSend`). Nothing is
    ///     asked otherwise: a share of files then goes to the outbox anyway, and the app would leave
    ///     for nothing.
    public static func asksAppToLeave(route: FileShareRoute, presence: Presence?,
                                      routeWithoutApp: FileShareRoute, hostActive: Bool) -> Bool {
        guard hostActive, route == .queue(.appReachable), presence?.phase == .grace else { return false }
        if case .directFiles = routeWithoutApp { return true }
        return false
    }

    /// What the app does when a sheet asks it to leave the network. Pure.
    ///
    /// - Parameters:
    ///   - phase: where the app stands (`AppModel.backgroundPhase`; foreground also for an app
    ///     launched in the background).
    ///   - busy: why the app must stay on the network, nil if nothing is in flight: no transfer
    ///     with any device is active, and no share of the outbox is being claimed, offered or sent.
    public static func appAnswer(phase: Presence.Phase, busy: String?) -> AppLeaveAnswer {
        switch phase {
        case .foreground: .stay("in front")
        case .suspended: .alreadyLeft
        case .grace: busy.map { .stay($0) } ?? .leave
        }
    }
}

/// What the sheet does with a share it did not send at once (`ShareRouting.sheetAction`).
public enum SheetAction: Sendable, Equatable {
    /// To the app: "Choose in Warp Transfer", the first-run cases, the app in front.
    case toApp
    /// Tried again from the sheet: "Looking for <device>…", peers.json read again on each pass.
    case lookForDevice
    /// "Waiting for Warp Transfer to finish…": another sheet holds the ports, or the app in its
    /// grace period stays on the network.
    case waitForApp
    /// A text sent from the sheet as the file "Shared text.txt", with the rules for files.
    case sendAsFile
}

/// The app's answer to a sheet that asks it to leave the network (`ShareRouting.appAnswer`).
public enum AppLeaveAnswer: Sendable, Equatable {
    /// In its grace period with nothing in flight: it leaves now, and posts
    /// `OutboxSignal.appLeftNetwork` once its session has stopped.
    case leave
    /// Off the network already: it posts `OutboxSignal.appLeftNetwork`, after any suspend still
    /// under way.
    case alreadyLeft
    /// It stays, and says nothing: the sheet's wait runs out.
    case stay(String)
}
