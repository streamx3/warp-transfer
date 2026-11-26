// SPDX-License-Identifier: MPL-2.0

import Foundation
import Sodium

/// The group-code envelope around a peer's certificate: NaCl `crypto_secretbox`
/// (XSalsa20-Poly1305) under the group key, laid out as nonce(24) || tag(16) || ciphertext,
/// then MIME base64 text.
///
/// Opening it successfully is the only proof of group membership the protocol has.
public enum CertEnvelope {
    public enum OpenError: Error, Equatable {
        case notBase64
        case tooShort
        /// Authentication failed: almost always a different group code.
        case wrongGroupCode
    }

    static let overhead = 24 + 16
    /// A sealed RSA-2048 certificate is about 1.1 KB; anything wildly larger is not one.
    static let maximumSealedBytes = 64 * 1024

    public static func seal(_ plaintext: Data, key: GroupKey) -> String {
        let sodium = Sodium()
        let boxed: [UInt8] = sodium.secretBox.seal(message: Array(plaintext), secretKey: key.bytes)!
        return MIMEBase64.encode(boxed)
    }

    public static func open(_ text: String, key: GroupKey) throws(OpenError) -> Data {
        guard let raw = MIMEBase64.decode(text) else { throw .notBase64 }
        guard raw.count > overhead, raw.count <= maximumSealedBytes else { throw .tooShort }
        let sodium = Sodium()
        guard let plain = sodium.secretBox.open(nonceAndAuthenticatedCipherText: Array(raw),
                                                 secretKey: key.bytes) else {
            throw .wrongGroupCode
        }
        return Data(plain)
    }
}
