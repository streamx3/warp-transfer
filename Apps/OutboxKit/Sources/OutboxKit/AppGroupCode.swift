// SPDX-License-Identifier: MPL-2.0

import Foundation
import Security

/// The app's group code, read in place from the app's own Keychain item. For the share extension,
/// whose entitlements list the app's access group; the app itself has no such entitlement and
/// must keep none, or its default group (and with it the stored item) would change.
///
/// Strict on purpose: only the app's item counts. A missing item, a missing entitlement or a
/// locked keychain is `unavailable`, which means "leave the share to the app", never "use the
/// default code". Nothing here ever writes. The code is a secret: never log it.
public enum AppGroupCode {
    /// The app's item. Must match `SettingsStore.groupCodeItem` (Apps/Shared/AppSettings.swift).
    public static let service = "com.streamx3.warptransfer.group-code"
    public static let account = "group-code"
    /// The app keeps the item in its default access group, its application identifier
    /// "<team>.com.streamx3.warptransfer.ios". Matched by suffix, so the team never appears here.
    public static let appGroupSuffix = ".com.streamx3.warptransfer.ios"

    public enum Outcome: Sendable, Equatable, CustomStringConvertible {
        case code(String)
        case unavailable(String)

        /// Never shows the code.
        public var description: String {
            switch self {
            case .code: "group code read"
            case .unavailable(let why): "no group code: \(why)"
            }
        }
    }

    /// Searches every access group the caller holds. Blocks; call it off the main thread.
    public static func read() -> Outcome {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let item = result as? [String: Any]
        return interpret(status: status, accessGroup: item?[kSecAttrAccessGroup as String] as? String,
                         data: item?[kSecValueData as String] as? Data)
    }

    /// What a Keychain answer means. Pure.
    public static func interpret(status: OSStatus, accessGroup: String?, data: Data?) -> Outcome {
        switch status {
        case errSecSuccess: break
        case errSecItemNotFound: return .unavailable("none stored")
        case errSecMissingEntitlement: return .unavailable("no access to the app's keychain group")
        case errSecInteractionNotAllowed: return .unavailable("the keychain is locked")
        default: return .unavailable("keychain status \(status)")
        }
        guard let accessGroup, accessGroup.count > appGroupSuffix.count, accessGroup.hasSuffix(appGroupSuffix) else {
            return .unavailable("the item found is not the app's")
        }
        guard let data, !data.isEmpty, let code = String(data: data, encoding: .utf8) else {
            return .unavailable("the stored value is not text")
        }
        return .code(code)
    }
}
