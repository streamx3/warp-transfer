// SPDX-License-Identifier: MPL-2.0

import Foundation
import OutboxKit
import UserNotifications

/// The extension's own "Ready to send" notification, for a job the app cannot take now.
///
/// Whether a notification posted by a share extension is shown, and which process gets the tap,
/// is undocumented (spike S1). So the sheet's end screen never depends on it. It uses the app's
/// category and request id, so a later one from the app replaces it, and the app can withdraw it.
enum ShareNotice {
    /// Posts it if the user already allows notifications. It never asks: the app does that.
    /// `summary` is "3 photos", "report.pdf" or "Message"; `device` is nil for "choose in the app".
    static func post(job: UUID, summary: String, device: String?) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            Diagnostics.log.notice("notice not posted: notifications are not allowed")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "Ready to send"
        content.body = if let device { "\(summary) to \(device). Tap to send." } else { "\(summary). Tap to choose a device." }
        content.categoryIdentifier = NoticeKeys.category
        content.userInfo = [NoticeKeys.jobKey: job.uuidString]
        let request = UNNotificationRequest(identifier: NoticeKeys.requestID(for: job), content: content, trigger: nil)
        do {
            try await center.add(request)
            Diagnostics.log.notice("notice posted")
        } catch {
            Diagnostics.log.error("notice failed: \(error, privacy: .public)")
        }
    }

    /// Removes it again: the app sent the job while it was being posted.
    static func withdraw(job: UUID) {
        let center = UNUserNotificationCenter.current()
        let id = NoticeKeys.requestID(for: job)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
        Diagnostics.log.notice("notice withdrawn: the job has gone")
    }
}
