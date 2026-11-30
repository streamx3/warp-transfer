// SPDX-License-Identifier: MPL-2.0

import Foundation
import UserNotifications
import WarpCore
#if os(iOS)
import OutboxKit
#endif

/// The app's local notifications: an offer waiting for an answer, an item received (or a receive
/// that failed) and a text message. Each is posted only when the user cannot already see it, that
/// is, unless the app is active with that device's page on screen.
///
/// Notifications are posted from the app layer, never from WarpCore: the CLI and the test runner
/// are not app bundles, and `UNUserNotificationCenter` needs one.
@MainActor
final class Notifier {
    enum Category {
        static let offer = "TRANSFER_OFFER"
        static let received = "TRANSFER_RECEIVED"
        static let failed = "TRANSFER_FAILED"
        static let text = "TEXT_MESSAGE"
    }

    enum Action {
        static let accept = "ACCEPT"
        static let decline = "DECLINE"
    }

    /// Keys of `UNNotificationContent.userInfo`. Plain strings only.
    enum Key {
        static let peer = "peer"
        static let transferKey = "transfer"
    }

    private var center: UNUserNotificationCenter { .current() }
    private var askedForPermission = false
    /// What this process has posted, per device. Only these are removed when the user opens the
    /// device's page: a text notification left from an earlier run is the only copy of that
    /// message (notes are not stored), so it stays in Notification Center.
    private var posted: [ConnectID: Set<String>] = [:]

    /// Registers the categories and their buttons. Call once, before the app finishes launching.
    static func registerCategories() {
        #if os(iOS)
        // Accepting opens the app: the transfer runs only while the app does, and iOS gives a
        // background app a few seconds at most. It also means a locked phone has to be unlocked
        // first. Declining needs one short request and works from the lock screen.
        let acceptOptions: UNNotificationActionOptions = [.foreground]
        #else
        let acceptOptions: UNNotificationActionOptions = []
        #endif
        let accept = UNNotificationAction(identifier: Action.accept, title: "Accept", options: acceptOptions)
        let decline = UNNotificationAction(identifier: Action.decline, title: "Decline", options: [.destructive])
        // File and device names stay off the lock screen when previews are hidden.
        let categories: Set<UNNotificationCategory> = [
            UNNotificationCategory(identifier: Category.offer, actions: [accept, decline], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "A device wants to send you files",
                                   options: []),
            UNNotificationCategory(identifier: Category.received, actions: [], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "Files received", options: []),
            UNNotificationCategory(identifier: Category.failed, actions: [], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "A transfer failed", options: []),
            UNNotificationCategory(identifier: Category.text, actions: [], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "New message", options: []),
        ]
        #if os(iOS)
        // A queued share's "Ready to send", posted by the app or the share extension. No buttons:
        // a tap opens the app, which sends it.
        let outboxReady = UNNotificationCategory(identifier: NoticeKeys.category, actions: [], intentIdentifiers: [],
                                                 hiddenPreviewsBodyPlaceholder: "A share is ready to send",
                                                 options: [])
        UNUserNotificationCenter.current().setNotificationCategories(categories.union([outboxReady]))
        #else
        UNUserNotificationCenter.current().setNotificationCategories(categories)
        #endif
    }

    /// Removes offer notifications left by an earlier run. Offers live only in memory, so their
    /// buttons can do nothing now. Call before launch finishes, before this run posts anything.
    /// (Removing them does not cancel an answer that is launching the app; it is still delivered.)
    static func removeStaleOffers() {
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered
                .filter { $0.request.content.categoryIdentifier == Category.offer }
                .map(\.request.identifier)
            // The center is fetched again here rather than captured: it is not Sendable.
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// Asks once per launch, and only while the app is in front (the system shows the prompt
    /// then). Denial is fine: the device list still shows what arrived.
    func requestPermissionIfNeeded() {
        guard !askedForPermission else { return }
        askedForPermission = true
        let center = center
        Task {
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    // MARK: Posting

    func postOffer(_ transfer: TransferSnapshot) {
        let content = UNMutableNotificationContent()
        content.title = "\(transfer.peerName) wants to send you files"
        var body = "\(transfer.title) · \(transfer.totalBytes.byteCount)"
        if transfer.itemCount > 1 { body += " · \(transfer.itemCount) items" }
        if transfer.insufficientSpace { body += "\nNot enough free space." }
        else if transfer.wouldOverwrite { body += "\nSome items already exist." }
        content.body = body
        content.sound = .default
        content.categoryIdentifier = Category.offer
        post(content, id: Self.offerID(transfer.id), transfer: transfer.id)
    }

    func postReceived(_ transfer: TransferSnapshot) {
        let content = UNMutableNotificationContent()
        content.title = "Received from \(transfer.peerName)"
        var body = "\(transfer.title) · \(transfer.totalBytes.byteCount)"
        if transfer.itemCount > 1 { body += " · \(transfer.itemCount) items" }
        if case .finishedWithWarning(let warning) = transfer.state { body += "\n\(warning)" }
        content.body = body
        content.categoryIdentifier = Category.received
        post(content, id: Self.resultID(transfer.id), transfer: transfer.id)
    }

    func postFailed(_ transfer: TransferSnapshot, reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "Transfer from \(transfer.peerName) failed"
        content.body = "\(transfer.title): \(reason)"
        content.categoryIdentifier = Category.failed
        post(content, id: Self.resultID(transfer.id), transfer: transfer.id)
    }

    func postText(_ note: NoteItem, from peerName: String) {
        let content = UNMutableNotificationContent()
        content.title = peerName
        content.body = note.text
        content.sound = .default
        content.categoryIdentifier = Category.text
        content.threadIdentifier = note.peer.rawValue
        content.userInfo = [Key.peer: note.peer.rawValue]
        let id = "text.\(note.id.uuidString)"
        posted[note.peer, default: []].insert(id)
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// The offer was answered or withdrawn: its notification must not offer buttons any more.
    func withdrawOffer(_ id: TransferID) {
        withdraw(Self.offerID(id), from: id.peer)
    }

    /// A transfer's "received" or "failed" notification is out of date (it is being retried).
    func withdrawResult(_ id: TransferID) {
        withdraw(Self.resultID(id), from: id.peer)
    }

    /// The user is looking at this device now: what this run posted about it is no longer news.
    func withdrawAll(from peer: ConnectID) {
        guard let ids = posted.removeValue(forKey: peer), !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: Array(ids))
        center.removePendingNotificationRequests(withIdentifiers: Array(ids))
    }

    private func withdraw(_ id: String, from peer: ConnectID) {
        posted[peer]?.remove(id)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    private func post(_ content: UNMutableNotificationContent, id: String, transfer: TransferID) {
        content.threadIdentifier = transfer.peer.rawValue
        content.userInfo = [Key.peer: transfer.peer.rawValue, Key.transferKey: String(transfer.key)]
        posted[transfer.peer, default: []].insert(id)
        // Errors (notifications not allowed, for one) mean there is nothing to show; the device
        // list still has it.
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private static func offerID(_ id: TransferID) -> String { "offer.\(id)" }
    private static func resultID(_ id: TransferID) -> String { "result.\(id)" }

    #if os(iOS)
    // MARK: Shares (iOS)

    /// "Ready to send …" for a share the app cannot send now. The same id as the share
    /// extension's, so either replaces the other. Returns whether the system took it.
    func postOutboxReady(job: UUID, summary: String, device: String?) async -> Bool {
        let body = if let device { "\(summary) to \(device). Tap to send." } else { "\(summary). Tap to choose a device." }
        return await Self.addOutboxReady(job: job, body: body)
    }

    /// The share was sent or removed.
    func withdrawOutboxReady(_ job: UUID) {
        let id = NoticeKeys.requestID(for: job)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    /// Off the main actor, with the center fetched here: it is not Sendable.
    private nonisolated static func addOutboxReady(job: UUID, body: String) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = "Ready to send"
        content.body = body
        content.categoryIdentifier = NoticeKeys.category
        content.userInfo = [NoticeKeys.jobKey: job.uuidString]
        let request = UNNotificationRequest(identifier: NoticeKeys.requestID(for: job), content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false   // notifications not allowed, for one
        }
    }
    #endif
}

/// What the user did with a notification, reduced to plain values.
struct NotificationAnswer: Sendable {
    enum Kind: Sendable { case open, accept, decline }
    let kind: Kind
    /// nil only for a share's "Ready to send", which names its job instead.
    let peer: ConnectID?
    let transfer: TransferID?
    #if os(iOS)
    /// The queued share a "Ready to send" notification is about.
    let outboxJob: UUID?
    #endif

    init?(actionIdentifier: String, userInfo: [AnyHashable: Any]) {
        let peer = (userInfo[Notifier.Key.peer] as? String).map(ConnectID.init(rawValue:))
        #if os(iOS)
        outboxJob = NoticeKeys.job(in: userInfo)
        guard peer != nil || outboxJob != nil else { return nil }
        #else
        guard peer != nil else { return nil }
        #endif
        self.peer = peer
        transfer = peer.flatMap { peer in
            (userInfo[Notifier.Key.transferKey] as? String)
                .flatMap(UInt64.init)
                .map { TransferID(peer: peer, key: $0) }
        }
        switch actionIdentifier {
        case Notifier.Action.accept: kind = .accept
        case Notifier.Action.decline: kind = .decline
        case UNNotificationDefaultActionIdentifier: kind = .open
        default: return nil   // dismissed, or an action from an older build
        }
    }
}

/// The notification center's delegate. The system may call it on any thread, so the methods are
/// nonisolated: they copy plain values out of the system objects and hop to the main actor.
final class NotificationResponder: NSObject, UNUserNotificationCenterDelegate, Sendable {
    /// Set by the app delegate before launch finishes; the model outlives the process.
    @MainActor static var model: AppModel?

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        #if os(iOS)
        // A share's "Ready to send" while the app is in front: its "From Share" cards list the
        // share already, and a banner would only drop over them.
        if NoticeKeys.job(in: notification.request.content.userInfo) != nil {
            completionHandler([])
            return
        }
        #endif
        let peer = (notification.request.content.userInfo[Notifier.Key.peer] as? String).map(ConnectID.init(rawValue:))
        Task { @MainActor in
            // Banners for everything except the page the user is looking at.
            if let peer, Self.model?.isOnScreen(peer) == true {
                completionHandler([])
            } else {
                completionHandler([.banner, .list, .sound])
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let answer = NotificationAnswer(actionIdentifier: response.actionIdentifier,
                                        userInfo: response.notification.request.content.userInfo)
        Task { @MainActor in
            if let answer { await Self.model?.handle(answer) }
            completionHandler()
        }
    }
}
