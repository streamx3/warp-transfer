// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

/// `ShareRouting.routeFiles`: one test per reason, in the order they are checked, plus the edges
/// of the size estimate.
@Suite struct FileRoutingTests {
    static let boot = "BOOT-A"
    let peer = PeerEntry(id: "THINKBOOK-1", title: "Andrii", hostname: "thinkbook", address: "192.168.1.54",
                         acceptsText: true, lastState: .online, lastOnlineAt: t0, port: 42100, authPort: 42101,
                         apiVersion: "2")
    let identity = AppIdentity(connectID: "IPHONE-1", hostname: "iOS-device", displayName: "Andrii",
                               localNetwork: .allowed, port: 42000, authPort: 42001)
    let files: [OutboxJob.File] = [.init(name: "IMG_0001.HEIC", bytes: 3_000_000, uti: "public.heic")]
    let route = FileRoute(address: "192.168.1.54", port: 42100, authPort: 42101, hostname: "thinkbook")

    func routeFiles(files: [OutboxJob.File]? = nil, totalBytes: UInt64? = 3_000_000, peer: PeerEntry?? = nil,
                    identity: AppIdentity?? = nil, presence: Presence? = .suspended(now: t0 - 120, pid: 1),
                    lease: SheetLease? = nil, now: Date = t0) -> FileShareRoute {
        ShareRouting.routeFiles(files: files ?? self.files, totalBytes: totalBytes, peer: peer ?? self.peer,
                                identity: identity ?? self.identity, presence: presence, lease: lease,
                                currentBoot: Self.boot, now: now)
    }

    @Test func aSmallShareToAUsableDeviceGoesFromTheSheet() {
        #expect(routeFiles() == .directFiles(route))
        // No presence file at all: the app is not reachable.
        #expect(routeFiles(presence: nil) == .directFiles(route))
    }

    /// Files need no messages: a device that takes none still has a file route.
    @Test func aDeviceWithoutMessagesStillTakesFiles() {
        var noText = peer
        noText.acceptsText = false
        #expect(noText.directRoute == nil)
        #expect(routeFiles(peer: noText) == .directFiles(route))
    }

    @Test func noDevice() {
        #expect(routeFiles(peer: .some(nil)) == .queue(.noDevice))
    }

    @Test func noRoute() {
        for change in [{ (p: inout PeerEntry) in p.apiVersion = "1" },        // api v1
                       { $0.lastState = .wrongGroupCode },
                       { $0.lastOnlineAt = nil },                              // never online
                       { $0.authPort = nil },
                       { $0.address = nil },
                       { $0.hostname = "" }] {
            var other = peer
            change(&other)
            #expect(routeFiles(peer: other) == .queue(.noRoute))
        }
    }

    @Test func noIdentity() {
        #expect(routeFiles(identity: .some(nil)) == .queue(.noIdentity))
    }

    @Test func localNetworkNotSeenAllowed() {
        for state in [AppIdentity.LocalNetwork.unknown, .denied] {
            var other = identity
            other.localNetwork = state
            #expect(routeFiles(identity: other) == .queue(.localNetwork))
        }
    }

    /// Fail closed: without the session's ports the sheet cannot hold the app's lock.
    @Test func noPorts() {
        for change in [{ (i: inout AppIdentity) in i.port = nil }, { $0.authPort = nil }, { $0.port = 0 },
                       { $0.authPort = 0 }] {
            var other = identity
            change(&other)
            #expect(routeFiles(identity: other) == .queue(.noPorts))
        }
    }

    @Test func appReachable() {
        #expect(routeFiles(presence: .foreground(now: t0 - 10, pid: 1)) == .queue(.appReachable))
        #expect(routeFiles(presence: .grace(until: t0 + 5, now: t0 - 15, pid: 1)) == .queue(.appReachable))
        // The grace ended a moment ago.
        #expect(routeFiles(presence: .grace(until: t0, now: t0 - 20, pid: 1)) == .directFiles(route))
    }

    @Test func busy() {
        let live = SheetLease(job: UUID(), stage: .pulling, renewedAt: t0 - 2, boot: Self.boot)
        #expect(routeFiles(lease: live) == .queue(.busy))
        let stale = SheetLease(job: UUID(), stage: .pulling, renewedAt: t0 - 6, boot: Self.boot)
        #expect(routeFiles(lease: stale) == .directFiles(route))
        let otherBoot = SheetLease(job: UUID(), renewedAt: t0, boot: "BOOT-B")
        #expect(routeFiles(lease: otherBoot) == .directFiles(route))
    }

    /// No size limit since 2026-12-10 (owner): a large share goes from the sheet too. Was
    /// `tooLarge`, which expected `.queue(.tooLarge)` for 2 GB.
    @Test func largeSharesGoFromTheSheet() {
        #expect(routeFiles(totalBytes: 2_000_000_000) == .directFiles(route))
        #expect(routeFiles(totalBytes: .max) == .directFiles(route))
    }

    /// The estimate still drives the "Keep this open" line; it no longer routes. 200,000,001 bytes
    /// was `.queue(.tooLarge)` before 2026-12-10.
    @Test func theEstimateEdges() {
        #expect(DirectFileLimits.maxBytes == 200_000_000)
        #expect(routeFiles(totalBytes: 200_000_000) == .directFiles(route))
        #expect(routeFiles(totalBytes: 200_000_001) == .directFiles(route))
        #expect(!DirectFileLimits.fits(bytes: 200_000_001))
        #expect(routeFiles(totalBytes: 0) == .directFiles(route))
        #expect(DirectFileLimits.estimate(forBytes: 200_000_000) == .seconds(20))
        #expect(DirectFileLimits.estimate(forBytes: 200_000_001) > .seconds(20))
        #expect(DirectFileLimits.estimate(forBytes: 150_000_000) == .seconds(15))
        #expect(DirectFileLimits.estimate(forBytes: 1) == .nanoseconds(100))
        #expect(DirectFileLimits.estimate(forBytes: .max) > .seconds(1_000_000_000))
    }

    /// While staging runs the total is unknown; with no size limit it does not matter. The two
    /// large cases expected `.queue(.tooLarge)` before 2026-12-10.
    @Test func whileStagingRuns() {
        let half = [OutboxJob.File(name: "a.mov", bytes: 150_000_000)]
        #expect(routeFiles(files: half, totalBytes: nil) == .directFiles(route))
        let over = half + [.init(name: "b.mov", bytes: 60_000_000)]
        #expect(routeFiles(files: over, totalBytes: nil) == .directFiles(route))
        #expect(routeFiles(files: [.init(name: "a", bytes: .max), .init(name: "b", bytes: 1)], totalBytes: nil)
            == .directFiles(route))
        #expect(routeFiles(files: [], totalBytes: nil) == .directFiles(route))
    }

    /// The order: the first reason that applies is the one given.
    @Test func reasonsInOrder() {
        var bad = identity
        bad.localNetwork = .denied
        bad.port = nil
        #expect(routeFiles(identity: bad, presence: .foreground(now: t0, pid: 1)) == .queue(.localNetwork))
        let live = SheetLease(job: UUID(), renewedAt: t0, boot: Self.boot)
        #expect(routeFiles(totalBytes: .max, presence: .foreground(now: t0, pid: 1), lease: live) == .queue(.appReachable))
        #expect(routeFiles(totalBytes: .max, lease: live) == .queue(.busy))
    }

    /// The text path is unchanged.
    @Test func textStillGoesItsOwnWay() {
        #expect(ShareRouting.route(textOnly: false, text: "", peer: peer, identity: identity) == .queue(.files))
    }
}
