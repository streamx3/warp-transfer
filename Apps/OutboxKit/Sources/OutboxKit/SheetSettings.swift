// SPDX-License-Identifier: MPL-2.0

import Foundation

/// The app's settings the share sheet reads, in the App Group's UserDefaults.
public enum SheetSettings {
    /// "Finish in Warp Transfer": a share the user leaves the sheet before it is sent is saved,
    /// and the app sends it the next time it is opened. Off by default (owner, 2026-12-10): the
    /// share is then dropped, and a notification says it was not sent.
    public static let finishInAppKey = "finishInAppAfterSheet"

    /// The App Group's defaults; nil if the group is not provisioned.
    public static var defaults: UserDefaults? { UserDefaults(suiteName: AppGroup.identifier) }

    /// Whether "Finish in Warp Transfer" is on. Off when unset or unreadable.
    public static func finishesInApp(_ defaults: UserDefaults? = SheetSettings.defaults) -> Bool {
        defaults?.bool(forKey: finishInAppKey) ?? false
    }
}
