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
