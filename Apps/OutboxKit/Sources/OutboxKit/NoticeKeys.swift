// SPDX-License-Identifier: MPL-2.0

import Foundation

/// The "Ready to send … Tap to send." notification. The extension may post it and the app posts
/// or withdraws it, so both must agree on these strings. When the app posts it, it also calls
/// `Outbox.markNoticed`, and the extension checks `Outbox.isNoticed` before posting its own.
public enum NoticeKeys {
    /// `UNNotificationCategory` identifier.
    public static let category = "OUTBOX_READY"
    /// `userInfo` key holding the job's UUID string.
    public static let jobKey = "outboxJob"

    /// One request per job, so posting again replaces the earlier one and the app can withdraw it.
    public static func requestID(for job: UUID) -> String {
        "outbox.\(job.uuidString)"
    }

    /// The job a notification's `userInfo` names, if any.
    public static func job(in userInfo: [AnyHashable: Any]) -> UUID? {
        (userInfo[jobKey] as? String).flatMap(UUID.init(uuidString:))
    }
}
