// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpWire
import X509

enum CertificateFetchError: Error, LocalizedError {
    case wrongGroupCode
    case noCertificate
    case legacyTimeout

    var errorDescription: String? {
        switch self {
        case .wrongGroupCode: "different group code"
        case .noCertificate: "the device sent no usable certificate"
        case .legacyTimeout: "no answer to the certificate request"
        }
    }
}

/// The v2 certificate request, shared by the session and `DirectNote`.
enum CertificateRequest {
    /// The RequestCertificate body. `ip` is the address we are asking, as deployed peers fill it.
    static func query(asking address: IPAddress, hostname: String) -> WireCertQuery {
        var query = WireCertQuery()
        query.ip = address.hostForURL
        query.hostname = hostname
        return query
    }

    /// Opens a sealed certificate with the group key and returns its PEM. Anything that does not
    /// open is `wrongGroupCode` only when authentication failed; anything else is `noCertificate`.
    static func open(_ sealed: String, key: GroupKey) throws(CertificateFetchError) -> String {
        let plain: Data
        do {
            plain = try CertEnvelope.open(sealed, key: key)
        } catch .wrongGroupCode {
            throw .wrongGroupCode
        } catch {
            throw .noCertificate
        }
        guard let text = String(data: plain, encoding: .utf8), text.contains("BEGIN CERTIFICATE") else {
            throw .noCertificate
        }
        return text
    }

    /// The certificate's subject common name: the host name, for deployed peers and for us.
    static func commonName(ofPEM pem: String) -> String? {
        guard let certificate = try? Certificate(pemEncoded: pem) else { return nil }
        for rdn in certificate.subject {
            for attribute in rdn where attribute.type == .RDNAttributeType.commonName {
                if let name = String(attribute.value) { return name }
            }
        }
        return nil
    }
}
