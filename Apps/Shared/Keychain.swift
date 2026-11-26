// SPDX-License-Identifier: MPL-2.0

import Foundation
import Security

/// One generic-password Keychain item holding a UTF-8 string.
///
/// The value is a secret (the group code). Never log, print or interpolate it.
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

    func read() -> String? {
        for dataProtection in Self.useDataProtection {
            var query = baseQuery(dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return nil
    }

    func write(_ value: String) throws {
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
        throw KeychainError(status: lastStatus)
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

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "The group code could not be saved in the Keychain (\(detail))."
    }
}
