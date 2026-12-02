// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct OutboxJobTests {
    @Test func filesJobRoundTrips() throws {
        let job = OutboxJob(
            createdAt: t0,
            target: .init(peer: "thinkbook-1A2B3C", title: "thinkbook", address: "192.168.1.98"),
            payload: .files([.init(name: "IMG_0001.HEIC", bytes: 3_145_728, uti: "public.heic"),
                             .init(name: "notes", bytes: 0)]),
            compress: false,
            offer: .init(key: 1_234_567_890_123, boot: "6F1A0C2E-0000-4000-8000-000000000001"),
            lastKnownState: .waiting, autoAttempts: 2, lastError: "Connection has been lost",
            reachedTransfer: true)
        let back = try OutboxJob.decoded(from: job.encoded())
        #expect(back == job)
    }

    @Test func textJobRoundTripsWithoutOptionals() throws {
        let job = OutboxJob(createdAt: t0, payload: .text("Example\nhttps://example.com/"), compress: true)
        let back = try OutboxJob.decoded(from: job.encoded())
        #expect(back == job)
        #expect(back.target == nil && back.offer == nil && back.lastError == nil)
        #expect(back.reachedTransfer == false && back.lastKnownState == .new && back.autoAttempts == 0)
    }

    /// Decision 10 keeps "withdrawn" as a job that was offered and names no key: job.json must
    /// say so as null, and read back exactly, or a new process would find a key to reuse.
    @Test func aWithdrawnJobRoundTrips() throws {
        let offered = OutboxJob(createdAt: t0, target: .init(peer: "thinkbook-1A2B3C", title: "thinkbook"),
                                payload: .files([.init(name: "IMG_0001.HEIC", bytes: 3_145_728)]), compress: false,
                                offer: .init(key: 1_234_567_890_123, boot: "6F1A0C2E-0000-4000-8000-000000000001"),
                                lastKnownState: .waiting, autoAttempts: 2)
        let withdrawn = ReofferPolicy.afterWithdrawal(of: offered, pullStarted: false)
        #expect(withdrawn.offer == nil && withdrawn.lastKnownState == .waiting && withdrawn.autoAttempts == 2)
        let data = try withdrawn.encoded()
        #expect(String(decoding: data, as: UTF8.self).contains(#""offer":null"#))
        #expect(try OutboxJob.decoded(from: data) == withdrawn)
    }

    @Test func largestKeyRoundTrips() throws {
        let job = OutboxJob(createdAt: t0, payload: .text("x"), compress: false, offer: .init(key: .max, boot: "b"))
        #expect(try OutboxJob.decoded(from: job.encoded()).offer?.key == .max)
    }

    @Test func everyStateRoundTrips() throws {
        for state in OutboxJob.State.allCases {
            let job = OutboxJob(createdAt: t0, payload: .text("x"), compress: false, lastKnownState: state)
            #expect(try OutboxJob.decoded(from: job.encoded()).lastKnownState == state)
        }
    }

    @Test func encodingIsSortedAndComplete() throws {
        let id = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let job = OutboxJob(id: id, createdAt: t0, payload: .files([.init(name: "a.pdf", bytes: 5)]), compress: false)
        let json = String(decoding: try job.encoded(), as: UTF8.self)
        #expect(json == """
            {"autoAttempts":0,"compress":false,"createdAt":"2027-01-15T08:00:00Z",\
            "id":"00000000-0000-4000-8000-000000000001","lastError":null,"lastKnownState":"new",\
            "offer":null,"payload":{"files":[{"bytes":5,"name":"a.pdf"}]},"reachedTransfer":false,\
            "target":null,"v":1}
            """)
        // The same job always writes the same bytes.
        #expect(try job.encoded() == job.encoded())
    }

    @Test func createdAtIsKeptToTheSecond() throws {
        let job = OutboxJob(createdAt: t0 + 0.75, payload: .text("x"), compress: false)
        #expect(job.createdAt == t0)
        #expect(try OutboxJob.decoded(from: job.encoded()) == job)
    }

    @Test(arguments: [
        (#"{"v":2,"#, Optional(2)),
        (#"{"v":0,"#, Optional(0)),
        (#"{"#, nil),
    ] as [(String, Int?)])
    func otherSchemaVersionsAreRefused(prefix: String, version: Int?) throws {
        let body = #""id":"00000000-0000-4000-8000-000000000001","createdAt":"2027-01-15T08:00:00Z","#
            + #""payload":{"text":"x"},"compress":false,"lastKnownState":"new","autoAttempts":0}"#
        #expect(throws: OutboxError.unsupportedSchema(version)) {
            try OutboxJob.decoded(from: Data((prefix + body).utf8))
        }
        // The same body under v 1 is fine, so the version alone was the reason.
        #expect(try OutboxJob.decoded(from: Data((#"{"v":1,"# + body).utf8)).payload == .text("x"))
    }

    @Test func missingReachedTransferMeansFalse() throws {
        let json = #"{"v":1,"id":"00000000-0000-4000-8000-000000000001","createdAt":"2027-01-15T08:00:00Z","#
            + #""payload":{"text":"x"},"compress":false,"lastKnownState":"stopped","autoAttempts":1}"#
        let job = try OutboxJob.decoded(from: Data(json.utf8))
        #expect(job.reachedTransfer == false && job.lastKnownState == .stopped)
    }

    @Test(arguments: [
        #"{"files":[],"text":"x"}"#,
        #"{}"#,
    ])
    func payloadNeedsExactlyOneKind(payload: String) {
        let json = #"{"v":1,"id":"00000000-0000-4000-8000-000000000001","createdAt":"2027-01-15T08:00:00Z","#
            + #""payload":\#(payload),"compress":false,"lastKnownState":"new","autoAttempts":0}"#
        #expect(throws: DecodingError.self) { try OutboxJob.decoded(from: Data(json.utf8)) }
    }

    @Test func unknownStateIsRefused() {
        let json = #"{"v":1,"id":"00000000-0000-4000-8000-000000000001","createdAt":"2027-01-15T08:00:00Z","#
            + #""payload":{"text":"x"},"compress":false,"lastKnownState":"paused","autoAttempts":0}"#
        #expect(throws: DecodingError.self) { try OutboxJob.decoded(from: Data(json.utf8)) }
    }

    @Test func totalBytes() {
        #expect(filesJob(UUID(), [.init(name: "a", bytes: 3), .init(name: "b", bytes: 4)]).totalBytes == 7)
        #expect(OutboxJob(payload: .text("é"), compress: false).totalBytes == 2)
    }

    @Test func totalBytesSaturatesInsteadOfTrapping() {
        #expect(filesJob(UUID(), [.init(name: "a", bytes: .max), .init(name: "b", bytes: 1)]).totalBytes == .max)
        #expect(filesJob(UUID(), [.init(name: "a", bytes: .max - 1), .init(name: "b", bytes: 1)]).totalBytes == .max)
        #expect(filesJob(UUID(), [.init(name: "a", bytes: .max), .init(name: "b", bytes: .max),
                                  .init(name: "c", bytes: 0)]).totalBytes == .max)
    }

    @Test func finalStates() {
        #expect(OutboxJob.State.allCases.filter(\.isFinal) == [.declined, .finished])
    }

    @Test func bootIDIsReadable() throws {
        let boot = try #require(currentBootID())
        #expect(UUID(uuidString: boot) != nil)
        #expect(currentBootID() == boot)
    }
}
