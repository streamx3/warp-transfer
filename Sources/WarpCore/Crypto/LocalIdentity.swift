// SPDX-License-Identifier: MPL-2.0

import _CryptoExtras
import Crypto
import Foundation
import SwiftASN1
import X509

/// This machine's TLS identity for one server lifetime: a fresh RSA-2048 key and a
/// self-signed certificate naming every local IP address.
///
/// Peers dial an IP literal and require that exact address to appear as an iPAddress SAN,
/// so the certificate must be rebuilt whenever the set of local addresses changes.
public struct LocalIdentity: Sendable {
    public let certificatePEM: String
    public let privateKeyPEM: String
    public let addresses: [IPAddress]
    public let hostname: String

    /// Builds a new identity. RSA key generation takes tens to hundreds of milliseconds, so
    /// call this off the main actor.
    public static func generate(hostname: String, addresses: [IPAddress], now: Date = Date()) throws -> LocalIdentity {
        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let name = try DistinguishedName { CommonName(hostname) }

        // IPv4 first, then IPv6; that is the order deployed peers produce.
        let ordered = addresses.filter(\.isV4) + addresses.filter { !$0.isV4 }
        let sans = SubjectAlternativeNames(ordered.map {
            GeneralName.ipAddress(ASN1OctetString(contentBytes: ArraySlice($0.bytes)))
        })
        let extensions: Certificate.Extensions
        if sans.isEmpty {
            extensions = Certificate.Extensions()
        } else {
            extensions = try Certificate.Extensions { Critical(sans) }
        }

        let certificate = try Certificate(
            version: .v3,
            serialNumber: randomSerial(),
            publicKey: .init(key.publicKey),
            notValidBefore: now.addingTimeInterval(-86_400),
            notValidAfter: now.addingTimeInterval(30 * 86_400),
            issuer: name,
            subject: name,
            signatureAlgorithm: .sha256WithRSAEncryption,
            extensions: extensions,
            issuerPrivateKey: .init(key)
        )
        return LocalIdentity(
            certificatePEM: try certificate.serializeAsPEM().pemString + "\n",
            // PKCS#8 ("BEGIN PRIVATE KEY"). Certificate.PrivateKey.serializeAsPEM would give
            // PKCS#1, which is not what peers or BoringSSL's PEM reader are fed elsewhere.
            privateKeyPEM: key.pkcs8PEMRepresentation,
            addresses: ordered,
            hostname: hostname
        )
    }

    /// The certificate sealed for handing to anyone who asks.
    public func sealedCertificate(for key: GroupKey) -> String {
        CertEnvelope.seal(Data(certificatePEM.utf8), key: key)
    }

    /// RFC 5280 caps serials at 20 octets. Twenty random bytes with the top bit cleared keep
    /// the DER INTEGER positive and exactly within that cap (159 bits of randomness).
    static func randomSerial() -> Certificate.SerialNumber {
        var bytes = (0..<20).map { _ in UInt8.random(in: 0...255) }
        bytes[0] &= 0x7F
        if bytes[0] == 0 { bytes[0] = 0x01 }
        return Certificate.SerialNumber(bytes: ArraySlice(bytes))
    }
}

/// An IP address as raw network-order bytes plus its canonical text form.
public struct IPAddress: Sendable, Hashable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(_ text: String) {
        var v4 = in_addr()
        var v6 = in6_addr()
        let unbracketed = text.hasPrefix("[") && text.hasSuffix("]") ? String(text.dropFirst().dropLast()) : text
        if inet_pton(AF_INET, unbracketed, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, unbracketed, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
    }

    public init?(bytes: [UInt8]) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        self.bytes = bytes
    }

    public var isV4: Bool { bytes.count == 4 }

    public var isLinkLocal: Bool {
        isV4 ? (bytes[0] == 169 && bytes[1] == 254) : (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)
    }

    public var isLoopback: Bool {
        isV4 ? bytes[0] == 127 : (bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1)
    }

    /// `inet_ntop` form: lowercase, `::`-compressed, no zone. This is the exact string peers
    /// compare against the SAN.
    public var description: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var copy = bytes
        let family = isV4 ? AF_INET : AF_INET6
        _ = inet_ntop(family, &copy, &buffer, socklen_t(buffer.count))
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Host part for a URL or gRPC target: IPv6 in brackets.
    public var hostForURL: String { isV4 ? description : "[\(description)]" }
}
