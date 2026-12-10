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

    /// Settings ▸ Experimental, "Allow sharing over VPN" and "Allow sharing over carrier
    /// network": the app's session and the share sheet's both listen, announce and dial there
    /// only when these are on. Off by default; the app writes them, the sheet reads them.
    public static let allowsVPNKey = "allowSharingOverVPN"
    public static let allowsCarrierKey = "allowSharingOverCarrier"

    /// Which of the two are on. Both off when unset or unreadable, and while the group code is the
    /// shipped default, which anyone could know (the core applies the same rule again).
    public static func outsideNetworks(_ defaults: UserDefaults? = SheetSettings.defaults,
                                       usesDefaultGroupCode: Bool) -> (vpn: Bool, carrier: Bool) {
        guard !usesDefaultGroupCode, let defaults else { return (false, false) }
        return (defaults.bool(forKey: allowsVPNKey), defaults.bool(forKey: allowsCarrierKey))
    }
}
