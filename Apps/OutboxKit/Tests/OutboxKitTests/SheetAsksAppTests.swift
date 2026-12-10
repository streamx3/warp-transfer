// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

/// The sheet asks an app in its grace period to leave the network, so that a share of files goes
/// from the sheet rather than waiting for a tap on the app's notification: when the sheet asks
/// (`ShareRouting.asksAppToLeave`) and what the app answers (`ShareRouting.appAnswer`).
@Suite struct SheetAsksAppTests {
    let route = FileRoute(address: "192.168.1.54", port: 42100, authPort: 42101, hostname: "thinkbook")
    let grace = Presence.grace(until: t0 + 15, now: t0 - 5, pid: 1)

    // MARK: The app's answer

    @Test func graceAndIdleLeaves() {
        #expect(ShareRouting.appAnswer(phase: .grace, busy: nil) == .leave)
    }

    @Test func graceAndBusyStays() {
        #expect(ShareRouting.appAnswer(phase: .grace, busy: "a transfer is under way")
            == .stay("a transfer is under way"))
        #expect(ShareRouting.appAnswer(phase: .grace, busy: "a share is being sent") == .stay("a share is being sent"))
    }

    /// An app in front (an iPad in Split View) is never pushed off the network, busy or not.
    @Test func inFrontStays() {
        #expect(ShareRouting.appAnswer(phase: .foreground, busy: nil) == .stay("in front"))
        #expect(ShareRouting.appAnswer(phase: .foreground, busy: "a transfer is under way") == .stay("in front"))
    }

    /// Off the network already: it says so at once, busy or not (a suspended app has nothing in flight).
    @Test func suspendedReportsLeftAtOnce() {
        #expect(ShareRouting.appAnswer(phase: .suspended, busy: nil) == .alreadyLeft)
        #expect(ShareRouting.appAnswer(phase: .suspended, busy: "a transfer is under way") == .alreadyLeft)
    }

    // MARK: When the sheet asks

    @Test func sheetAsksAnAppInItsGracePeriod() {
        #expect(ShareRouting.asksAppToLeave(route: .queue(.appReachable), presence: grace,
                                            routeWithoutApp: .directFiles(route), hostActive: true))
    }

    @Test func sheetAsksOnlyInGrace() {
        // In front: never.
        #expect(!ShareRouting.asksAppToLeave(route: .queue(.appReachable), presence: .foreground(now: t0, pid: 1),
                                             routeWithoutApp: .directFiles(route), hostActive: true))
        // Suspended or missing: the route goes from the sheet already, or queues for another reason.
        #expect(!ShareRouting.asksAppToLeave(route: .directFiles(route), presence: .suspended(now: t0, pid: 1),
                                             routeWithoutApp: .directFiles(route), hostActive: true))
        #expect(!ShareRouting.asksAppToLeave(route: .directFiles(route), presence: nil,
                                             routeWithoutApp: .directFiles(route), hostActive: true))
        // A grace presence, but the route queues for a reason checked before it.
        for reason in [QueueReason.noDevice, .noRoute, .noIdentity, .localNetwork, .noPorts] {
            #expect(!ShareRouting.asksAppToLeave(route: .queue(reason), presence: grace,
                                                 routeWithoutApp: .queue(reason), hostActive: true))
        }
    }

    /// The app would leave for nothing: the share still would not go from the sheet once it has.
    /// (`.tooLarge` was the other reason here until 2026-12-10; there is no size limit now.)
    @Test func sheetDoesNotAskWhenTheShareWouldStillQueue() {
        for reason in [QueueReason.busy, .noRoute] {
            #expect(!ShareRouting.asksAppToLeave(route: .queue(.appReachable), presence: grace,
                                                 routeWithoutApp: .queue(reason), hostActive: true))
        }
    }

    /// The host resigned active or left before Send: the share goes to the outbox anyway
    /// (`HostWatch.mayStartFileSend`), so the app is not pushed off the network for nothing.
    @Test func sheetDoesNotAskWhileTheHostIsNotActive() {
        #expect(!ShareRouting.asksAppToLeave(route: .queue(.appReachable), presence: grace,
                                             routeWithoutApp: .directFiles(route), hostActive: false))
    }

    /// With the real router: an app in its grace period holding back a share is asked, whatever its
    /// size (a 2 GB share was not asked before 2026-12-10: it went to the app).
    @Test func withTheRouter() {
        let peer = PeerEntry(id: "THINKBOOK-1", title: "Andrii", hostname: "thinkbook", address: "192.168.1.54",
                             acceptsText: true, lastState: .online, lastOnlineAt: t0, port: 42100, authPort: 42101,
                             apiVersion: "2")
        let identity = AppIdentity(connectID: "IPHONE-1", hostname: "iOS-device", displayName: "Andrii",
                                   localNetwork: .allowed, port: 42000, authPort: 42001)
        func asks(bytes: UInt64, presence: Presence?) -> Bool {
            let files = [OutboxJob.File(name: "IMG_0001.HEIC", bytes: bytes, uti: "public.heic")]
            func routed(_ presence: Presence?) -> FileShareRoute {
                ShareRouting.routeFiles(files: files, totalBytes: bytes, peer: peer, identity: identity,
                                        presence: presence, lease: nil, currentBoot: "BOOT-A", now: t0)
            }
            return ShareRouting.asksAppToLeave(route: routed(presence), presence: presence,
                                               routeWithoutApp: routed(nil), hostActive: true)
        }
        #expect(asks(bytes: 3_000_000, presence: grace))
        #expect(asks(bytes: 2_000_000_000, presence: grace))
        #expect(!asks(bytes: 3_000_000, presence: .foreground(now: t0, pid: 1)))
        #expect(!asks(bytes: 3_000_000, presence: .suspended(now: t0, pid: 1)))
        // A grace that ran out: not reachable, so the share goes from the sheet without asking.
        #expect(!asks(bytes: 3_000_000, presence: .grace(until: t0, now: t0 - 20, pid: 1)))
    }

    @Test func theSignalNamesAreDistinct() {
        let names = [OutboxSignal.name, OutboxSignal.networkWanted, OutboxSignal.networkReleased,
                     OutboxSignal.sheetWantsNetwork, OutboxSignal.appLeftNetwork]
        #expect(Set(names).count == names.count)
        #expect(DirectFileLimits.appLeave == .milliseconds(2500))
    }
}
