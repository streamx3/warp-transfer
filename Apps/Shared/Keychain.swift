// SPDX-License-Identifier: MPL-2.0

import Foundation
import Security

/// One generic-password Keychain item holding a UTF-8 string.
///
/// The value is a secret (the group code). Never log, print or interpolate it.
///
/// Every call can block for as long as the user takes to answer a system dialog: on macOS the
/// login keychain asks before an app it does not recognise reads or changes an item, and an
/// ad-hoc signed build is a new app after every rebuild. Call it off the main thread.
struct KeychainItem: Sendable {
    let service: String
    let account: String

    #if os(macOS)
    /// The data-protection keychain needs an application identifier, which ad-hoc signed builds do
    /// not have (errSecMissingEntitlement). Fall back to the login keychain for those.
    private static let useDataProtection = [true, false]
    #else
    private static let useDataProtection = [true]
    #endif

    /// The stored value, or nil when there is none. Throws when an item may exist but could not
    /// be read, for example because the user denied access or the keychain is locked: callers
    /// must not treat that as "no value", or a denied dialog would silently become the default.
    func read() throws(KeychainError) -> String? {
        var failure: OSStatus?
        for dataProtection in Self.useDataProtection {
            var query = baseQuery(dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                guard let data = result as? Data else { failure = errSecDecode; continue }
                return String(decoding: data, as: UTF8.self)
            case errSecItemNotFound, errSecMissingEntitlement:
                continue
            default:
                failure = status
            }
        }
        if let failure { throw KeychainError(status: failure, operation: .read) }
        return nil
    }

    func write(_ value: String) throws(KeychainError) {
        let data = Data(value.utf8)
        var lastStatus = errSecSuccess
        for dataProtection in Self.useDataProtection {
            let query = baseQuery(dataProtection: dataProtection)
            var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var add = query
                add[kSecValueData as String] = data
                if dataProtection {
                    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                }
                status = SecItemAdd(add as CFDictionary, nil)
            }
            if status == errSecSuccess { return }
            lastStatus = status
            if status != errSecMissingEntitlement { break }
        }
        throw KeychainError(status: lastStatus, operation: .save)
    }

    func delete() {
        for dataProtection in Self.useDataProtection {
            SecItemDelete(baseQuery(dataProtection: dataProtection) as CFDictionary)
        }
    }

    private func baseQuery(dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(macOS)
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        #endif
        return query
    }
}

struct KeychainError: LocalizedError, Equatable {
    enum Operation: Sendable { case read, save }

    let status: OSStatus
    let operation: Operation

    var errorDescription: String? {
        let detail = switch status {
        // What the login keychain returns when the user clicks Deny in its dialog.
        case errSecAuthFailed, errSecUserCanceled: "access was denied"
        default: SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        }
        return switch operation {
        case .read: "The group code could not be read from the Keychain (\(detail))."
        case .save: "The group code could not be saved in the Keychain (\(detail))."
        }
    }
}
