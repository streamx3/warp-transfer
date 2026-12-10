// SPDX-License-Identifier: MPL-2.0

import Foundation
import os
import OutboxKit
import SheetSend
import UserNotifications

/// The extension's own "Ready to send" notification, for a job the app cannot take now.
///
/// Whether a notification posted by a share extension is shown, and which process gets the tap,
/// is undocumented (spike S1). So the sheet's end screen never depends on it. It uses the app's
/// category and request id, so a later one from the app replaces it, and the app can withdraw it.
enum ShareNotice {
    /// Posts it if the user already allows notifications. It never asks: the app does that.
    /// `summary` is "3 photos", "report.pdf" or "Message"; `device` is nil for "choose in the app".
    /// Returns whether it was posted.
    @discardableResult
    static func post(job: UUID, summary: String, device: String?) async -> Bool {
        let body = if let device { "\(summary) to \(device). Tap to send." } else { "\(summary). Tap to choose a device." }
        return await post(job: job, title: "Ready to send", body: body)
    }

    /// For files the sheet began sending itself and left to the app (vault 18.10, step 2): "Waiting
    /// for thinkbook. Tap to send 3 photos from Warp Transfer.", "Photo wasn't sent completely to
    /// thinkbook. Tap to send again." A tap opens the job in the app, as the "Ready to send" one.
    /// Returns whether it was posted.
    @discardableResult
    static func post(job: UUID, title: String, body: String, actionable: Bool = true) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard allows(settings.authorizationStatus) else {
            Diagnostics.log.notice("notice not posted: notifications are not allowed")
            return false
        }
        do {
            try await center.add(request(job: job, title: title, body: body, actionable: actionable))
            Diagnostics.log.notice("notice posted")
            return true
        } catch {
            Diagnostics.log.error("notice failed: \(error, privacy: .public)")
            return false
        }
    }

    /// `post`, synchronously: for an expiry handler, or a hand-off after which the extension may
    /// be suspended at once, so that the notification is with the system before that. Waits at
    /// most `limit` for it to be taken. Returns whether it was posted in time.
    static func postNow(job: UUID, title: String, body: String, actionable: Bool = true,
                        limit: DispatchTimeInterval = .seconds(1)) -> Bool {
        let posted = OSAllocatedUnfairLock(initialState: false)
        let done = DispatchSemaphore(value: 0)
        // The completion handlers run on the notification center's own queue, never the caller's:
        // waiting here, on the main thread too, cannot hold them up.
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard allows(settings.authorizationStatus) else {
                done.signal()
                return
            }
            UNUserNotificationCenter.current().add(request(job: job, title: title, body: body,
                                                           actionable: actionable)) { error in
                if let error {
                    Diagnostics.log.error("notice failed: \(error, privacy: .public)")
                } else {
                    posted.withLock { $0 = true }
                }
                done.signal()
            }
        }
        if done.wait(timeout: .now() + limit) == .timedOut {
            Diagnostics.log.notice("notice: not confirmed within the limit")
        }
        let result = posted.withLock { $0 }
        Diagnostics.log.notice("notice \(result ? "posted" : "not posted", privacy: .public) at once")
        return result
    }

    /// Removes it again: the app sent the job while it was being posted.
    static func withdraw(job: UUID) {
        let center = UNUserNotificationCenter.current()
        let id = NoticeKeys.requestID(for: job)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
        Diagnostics.log.notice("notice withdrawn: the job has gone")
    }

    private static func allows(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }

    /// `actionable` false: for information only ("Not sent to thinkbook"), with no category and
    /// no job, so nothing on it sends anything.
    private static func request(job: UUID, title: String, body: String,
                                actionable: Bool = true) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if actionable {
            content.categoryIdentifier = NoticeKeys.category
            content.userInfo = [NoticeKeys.jobKey: job.uuidString]
        }
        return UNNotificationRequest(identifier: NoticeKeys.requestID(for: job), content: content, trigger: nil)
    }
}

/// The notification for a share of files the sheet began sending itself and left to the app
/// (vault 18.10, step 2), posted once: by the first of the expiry handler, a hand-off that could
/// not wait (both synchronously: the process may be suspended right after) and the last screen.
/// Its wording is `FileSendEnding.text`.
final class FileNotice: Sendable {
    private enum State: Sendable { case idle, posting, done(posted: Bool) }

    let job: UUID
    private let summary: String
    private let items: Int
    private let device: String
    private let appName: String
    private let state = OSAllocatedUnfairLock(initialState: State.idle)

    init(job: UUID, summary: String, items: Int, device: String, appName: String) {
        self.job = job
        self.summary = summary
        self.items = items
        self.device = device
        self.appName = appName
    }

    /// Synchronously (`ShareNotice.postNow`). Whether it is up; true while another path posts it.
    func postNow(_ kind: FileSendEnding.Notice) -> Bool {
        guard claim() else { return standing }
        let (title, body) = FileSendEnding.text(for: kind, summary: summary, items: items, device: device,
                                                appName: appName)
        return finish(ShareNotice.postNow(job: job, title: title, body: body))
    }

    /// From the last screen. Whether it is up; true while another path posts it.
    func post(_ kind: FileSendEnding.Notice) async -> Bool {
        guard claim() else { return standing }
        let (title, body) = FileSendEnding.text(for: kind, summary: summary, items: items, device: device,
                                                appName: appName)
        return finish(await ShareNotice.post(job: job, title: title, body: body))
    }

    private func claim() -> Bool {
        state.withLock { state in
            guard case .idle = state else { return false }
            state = .posting
            return true
        }
    }

    private func finish(_ posted: Bool) -> Bool {
        state.withLock { $0 = .done(posted: posted) }
        return posted
    }

    private var standing: Bool {
        state.withLock { state in
            if case .done(let posted) = state { return posted }
            return true
        }
    }
}
