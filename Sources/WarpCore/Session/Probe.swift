// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpWire
import X509

/// One-shot diagnostics that do not need a running session.
public enum WarpProbe {
    public struct CertificateSummary: Sendable {
        public var subject: String
        public var addresses: [String]
        public var notBefore: Date
        public var notAfter: Date
        public var sanIsCritical: Bool
        public var pem: String
    }

    /// Fetches a peer's sealed certificate over the plaintext registration port and opens it
    /// with the group code.
    public static func certificate(at host: String, authPort: UInt16 = 42001, groupCode: String) async throws -> CertificateSummary {
        guard let ip = IPAddress(host) else { throw WarpError.invalidAddress(host) }
        let q = CertificateRequest.query(asking: ip, hostname: HostName.current())
        let sealed = try await RegistrationCall.with(ip, port: authPort) {
            try await $0.requestCertificate(q, options: .timeout(.seconds(5))).box
        }
        let plain: Data
        do {
            plain = try CertEnvelope.open(sealed, key: GroupKey(code: groupCode))
        } catch .wrongGroupCode {
            throw WarpError.wrongGroupCode
        }
        let pem = String(decoding: plain, as: UTF8.self)
        let cert = try Certificate(pemEncoded: pem)
        let sans = (try? cert.extensions.subjectAlternativeNames) ?? nil
        let addresses: [String] = sans?.compactMap {
            if case .ipAddress(let octets) = $0 { return IPAddress(bytes: Array(octets.bytes))?.description }
            return nil
        } ?? []
        let critical = cert.extensions.first { $0.oid == .X509ExtensionID.subjectAlternativeName }?.critical ?? false
        return CertificateSummary(subject: cert.subject.description, addresses: addresses,
                                  notBefore: cert.notValidBefore, notAfter: cert.notValidAfter,
                                  sanIsCritical: critical, pem: pem)
    }
}
