// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
import X509
@testable import WarpCore

@Suite struct GroupKeyTests {
    @Test func matchesCapturedPeerKey() {
        // Hash observed for the interop VM's group code during live validation.
        #expect(GroupKey(code: "MyHomeGroup").hex == "b817fd9bf2e9c7bfa2921a9c4c3b989f50a62ee87c440d4b6b228bd3c0d11df6")
    }

    @Test func noUnicodeNormalisation() {
        let nfc = GroupKey(code: "Caf\u{E9}")
        let nfd = GroupKey(code: "Cafe\u{301}")
        #expect(nfc != nfd)
    }

    @Test func flagsInsecureDefault() {
        #expect(GroupKey(code: "Warpinator").isInsecureDefault)
        #expect(!GroupKey(code: "warpinator").isInsecureDefault)
    }
}

@Suite struct MIMEBase64Tests {
    @Test(arguments: [0, 1, 56, 57, 58, 114, 1086])
    func wrapsLikePythonEncodebytes(length: Int) {
        let data = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let text = MIMEBase64.encode(data)
        if length == 0 {
            #expect(text == "")
            return
        }
        #expect(text.hasSuffix("\n"))
        let lines = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.dropLast().allSatisfy { $0.count == 76 })
        #expect(lines.last!.count <= 76 && !lines.last!.isEmpty)
        #expect(MIMEBase64.decode(text) == data)
    }

    @Test func decodeToleratesAnyWrapping() {
        let data = Data((0..<200).map { UInt8($0) })
        let flat = data.base64EncodedString()
        #expect(MIMEBase64.decode(flat) == data)
        #expect(MIMEBase64.decode(MIMEBase64.encode(data).replacingOccurrences(of: "\n", with: "\r\n")) == data)
        #expect(MIMEBase64.decode("not*base64") == nil)
    }
}

@Suite struct EnvelopeTests {
    static func fixture() throws -> String {
        let url = try #require(Bundle.module.url(forResource: "sealed-cert-MyHomeGroup", withExtension: "b64", subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func opensCertificateSealedByRealPeer() throws {
        let plain = try CertEnvelope.open(Self.fixture(), key: GroupKey(code: "MyHomeGroup"))
        let pem = try #require(String(data: plain, encoding: .utf8))
        #expect(pem.hasPrefix("-----BEGIN CERTIFICATE-----\n"))
        let cert = try Certificate(pemEncoded: pem)
        let san = try #require(try cert.extensions.subjectAlternativeNames)
        #expect(cert.extensions.first { $0.oid == .X509ExtensionID.subjectAlternativeName }?.critical == true)
        #expect(san.allSatisfy { if case .ipAddress = $0 { true } else { false } })
    }

    @Test func wrongCodeIsDetected() throws {
        #expect(throws: CertEnvelope.OpenError.wrongGroupCode) {
            try CertEnvelope.open(Self.fixture(), key: GroupKey(code: "SomeOtherGroup"))
        }
    }

    @Test func roundTripAndSize() throws {
        let key = GroupKey(code: "test")
        let message = Data(repeating: 0x41, count: 1046)
        let sealed = CertEnvelope.seal(message, key: key)
        #expect(MIMEBase64.decode(sealed)!.count == 1046 + 40)
        #expect(try CertEnvelope.open(sealed, key: key) == message)
    }

    @Test func tamperIsDetected() throws {
        let key = GroupKey(code: "test")
        var raw = MIMEBase64.decode(CertEnvelope.seal(Data("hello".utf8), key: key))!
        raw[30] ^= 1
        #expect(throws: CertEnvelope.OpenError.wrongGroupCode) {
            try CertEnvelope.open(MIMEBase64.encode(raw), key: key)
        }
    }
}

@Suite struct LocalIdentityTests {
    @Test func certificateHasProtocolShape() throws {
        let addrs = [IPAddress("fd00::1")!, IPAddress("192.168.56.1")!]
        let id = try LocalIdentity.generate(hostname: "testhost", addresses: addrs)
        #expect(id.privateKeyPEM.hasPrefix("-----BEGIN PRIVATE KEY-----\n"))
        #expect(id.privateKeyPEM.hasSuffix("-----END PRIVATE KEY-----\n"))
        #expect(id.certificatePEM.hasSuffix("-----END CERTIFICATE-----\n"))

        let cert = try Certificate(pemEncoded: id.certificatePEM)
        #expect(cert.version == .v3)
        #expect(cert.subject == cert.issuer)
        #expect(cert.signatureAlgorithm == .sha256WithRSAEncryption)
        #expect(cert.extensions.count == 1)
        let ext = try #require(cert.extensions.first)
        #expect(ext.critical)
        let san = try #require(try cert.extensions.subjectAlternativeNames)
        let ips = san.compactMap { name -> [UInt8]? in
            if case .ipAddress(let o) = name { return Array(o.bytes) } else { return nil }
        }
        #expect(ips == [addrs[1].bytes, addrs[0].bytes])  // IPv4 first
        let serial = Array(cert.serialNumber.bytes)
        #expect(serial.count <= 20 && serial[0] & 0x80 == 0)
        let span = cert.notValidAfter.timeIntervalSince(cert.notValidBefore)
        #expect(abs(span - 31 * 86_400) < 2)
        #expect(cert.issuer.description.contains("testhost"))
    }

    @Test func sealedCertOpensWithSameCode() throws {
        let id = try LocalIdentity.generate(hostname: "h", addresses: [IPAddress("10.0.0.2")!])
        let key = GroupKey(code: "MyHomeGroup")
        let pem = try CertEnvelope.open(id.sealedCertificate(for: key), key: key)
        #expect(String(data: pem, encoding: .utf8) == id.certificatePEM)
    }
}

@Suite struct IPAddressTests {
    @Test func canonicalText() {
        #expect(IPAddress("FD00:0:0:0:0:0:0:1")!.description == "fd00::1")
        #expect(IPAddress("[fe80::1]")!.isLinkLocal)
        #expect(IPAddress("127.0.0.1")!.isLoopback)
        #expect(IPAddress("192.168.1.92")!.hostForURL == "192.168.1.92")
        #expect(IPAddress("::1")!.hostForURL == "[::1]")
        #expect(IPAddress("nonsense") == nil)
    }
}

@Suite struct ZlibTests {
    @Test func producesRFC1950() throws {
        let input = Data(repeating: 0x61, count: 10_000)
        let packed = try Zlib.compress(input)
        #expect(packed.first == 0x78)
        #expect(try Zlib.decompress(packed, limit: 20_000) == input)
    }

    @Test func emptyPassesThrough() throws {
        #expect(try Zlib.compress(Data()).isEmpty)
        #expect(try Zlib.decompress(Data(), limit: 1).isEmpty)
    }

    @Test func boundedInflate() throws {
        let packed = try Zlib.compress(Data(repeating: 0, count: 5_000_000))
        #expect(throws: Zlib.Failure.outputTooLarge(limit: 4_194_304)) {
            try Zlib.decompress(packed, limit: 4_194_304)
        }
    }

    @Test func truncatedAndCorrupt() throws {
        let packed = try Zlib.compress(Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
        #expect(throws: Zlib.Failure.truncated) { try Zlib.decompress(packed.prefix(packed.count / 2), limit: 1 << 20) }
        var bad = packed; bad[bad.count - 1] ^= 0xFF
        #expect(throws: (any Error).self) { try Zlib.decompress(bad, limit: 1 << 20) }
    }

    @Test func pythonCompressedFixture() throws {
        // zlib.compress(b"hello hello hello hello") from CPython 3.15, default level.
        let python = Data([0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0x40, 0x27, 0x01,
                           0x68, 0x03, 0x08, 0xb1])
        #expect(try Zlib.decompress(python, limit: 100) == Data("hello hello hello hello".utf8))
    }
}

@Suite struct ConnectIDTests {
    @Test func shape() {
        let id = ConnectID.generate(hostname: String(repeating: "abc", count: 20))
        let parts = id.rawValue.split(separator: "-")
        #expect(parts[0].count == 42)
        #expect(parts[1].count == 20)
        #expect(parts[1].allSatisfy { "0123456789ABCDEF".contains($0) })
        #expect(id.rawValue.count == 63)
    }

    @Test func fromInstance() {
        #expect(ConnectID.fromInstanceName("THINKBOOK-0123456789ABCDEF0123._warpinator._tcp.local.").rawValue
                == "THINKBOOK-0123456789ABCDEF0123")
    }
}
