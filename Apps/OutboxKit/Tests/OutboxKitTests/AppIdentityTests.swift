// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct AppIdentityTests {
    let identity = AppIdentity(connectID: "IPHONE-0123456789ABCDEF0123", hostname: "iPhone", displayName: "Andrii",
                               localNetwork: .allowed)

    @Test func roundTrip() throws {
        let temp = try TempDir()
        let file = IdentityFile(root: temp.url)
        try file.write(identity, now: t0)
        #expect(file.read() == identity)
        let text = try String(contentsOf: file.url, encoding: .utf8)
        #expect(text.contains(#""v":1"#) && text.contains(#""localNetwork":"allowed""#) && text.contains(#""updatedAt":"#))
    }

    @Test func missingCorruptOrNewerMeansNone() throws {
        let temp = try TempDir()
        let file = IdentityFile(root: temp.url)
        #expect(file.read() == nil)

        try Data("{\"v\":1,".utf8).write(to: file.url)
        #expect(file.read() == nil)

        let newer = #"{"v":2,"connectID":"X","hostname":"h","displayName":"d","localNetwork":"allowed","updatedAt":"2027-01-15T08:00:00Z"}"#
        try Data(newer.utf8).write(to: file.url)
        #expect(file.read() == nil)

        let empty = #"{"v":1,"connectID":"","hostname":"h","displayName":"d","localNetwork":"allowed","updatedAt":"2027-01-15T08:00:00Z"}"#
        try Data(empty.utf8).write(to: file.url)
        #expect(file.read() == nil)
    }

    @Test func unknownLocalNetworkValueReadsAsUnknown() throws {
        let temp = try TempDir()
        let file = IdentityFile(root: temp.url)
        let json = #"{"v":1,"connectID":"X","hostname":"h","displayName":"d","localNetwork":"restricted","updatedAt":"2027-01-15T08:00:00Z"}"#
        try Data(json.utf8).write(to: file.url)
        #expect(file.read()?.localNetwork == .unknown)
        #expect(file.read()?.connectID == "X")
    }

    /// The ports of the app's session (18.10 step 2). v stays 1 either way.
    @Test func withPorts() throws {
        let temp = try TempDir()
        let file = IdentityFile(root: temp.url)
        var ported = identity
        ported.port = 42000
        ported.authPort = 42001
        try file.write(ported, now: t0)
        #expect(file.read() == ported)
        #expect(file.read()?.ports == .init(port: 42000, authPort: 42001))
        let text = try String(contentsOf: file.url, encoding: .utf8)
        #expect(text.contains(#""v":1"#) && text.contains(#""port":42000"#) && text.contains(#""authPort":42001"#))
    }

    /// A file written before the ports, or by the app while it applies a port change: nil, so the
    /// sheet queues with `.noPorts`.
    @Test func withoutPorts() throws {
        let temp = try TempDir()
        let file = IdentityFile(root: temp.url)
        let old = #"{"v":1,"connectID":"X","hostname":"h","displayName":"d","localNetwork":"allowed","updatedAt":"2027-01-15T08:00:00Z"}"#
        try Data(old.utf8).write(to: file.url)
        let read = try #require(file.read())
        #expect(read.port == nil && read.authPort == nil && read.ports == nil)

        try file.write(identity, now: t0)
        let text = try String(contentsOf: file.url, encoding: .utf8)
        #expect(!text.contains("port"))
        #expect(file.read()?.ports == nil)
    }

    @Test func portsNeedBoth() {
        for (port, authPort) in [(UInt16?(42000), UInt16?(nil)), (nil, 42001), (0, 42001), (42000, 0)] {
            var partial = identity
            partial.port = port
            partial.authPort = authPort
            #expect(partial.ports == nil)
        }
    }

    @Test func rewritingReplaces() throws {
        let temp = try TempDir()
        let file = IdentityFile(root: temp.url)
        try file.write(identity)
        var changed = identity
        changed.displayName = "Someone else"
        changed.localNetwork = .denied
        try file.write(changed)
        #expect(file.read() == changed)
    }
}
