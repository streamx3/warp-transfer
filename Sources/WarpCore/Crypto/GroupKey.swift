// SPDX-License-Identifier: MPL-2.0

import Crypto
import Foundation

/// The symmetric key every member of a group derives from the shared group code.
///
/// The key is SHA-256 over the code's UTF-8 bytes, exactly as typed. No Unicode
/// normalisation is applied: two codes that look identical but differ in composition
/// (NFC vs NFD) are different groups, which is also how the deployed protocol behaves.
public struct GroupKey: Sendable, Equatable {
    /// The code that ships as the default and means "no real secret".
    public static let insecureDefaultCode = "Warpinator"

    public let bytes: [UInt8]
    public let isInsecureDefault: Bool

    public init(code: String) {
        bytes = Array(SHA256.hash(data: Data(code.utf8)))
        // Byte comparison on purpose; String == would fold canonically equivalent forms.
        isInsecureDefault = Array(code.utf8) == Array(Self.insecureDefaultCode.utf8)
    }

    /// Hex fingerprint for logs and tests. Never log the code itself.
    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }
}
