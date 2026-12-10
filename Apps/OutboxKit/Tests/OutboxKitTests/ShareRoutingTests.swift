// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct ShareRoutingTests {
    let peer = PeerEntry(id: "THINKBOOK-1", title: "Andrii", hostname: "thinkbook", address: "192.168.1.98",
                         acceptsText: true, lastState: .online, lastOnlineAt: t0, port: 42000, authPort: 42001,
                         apiVersion: "2")
    let identity = AppIdentity(connectID: "IPHONE-1", hostname: "iPhone", displayName: "Andrii", localNetwork: .allowed)
    let link = "Example\nhttps://example.org/page"

    @Test func textToAUsableDeviceGoesDirect() {
        #expect(ShareRouting.route(textOnly: true, text: link, peer: peer, identity: identity)
            == .direct(DirectRoute(address: "192.168.1.98", port: 42000, authPort: 42001, hostname: "thinkbook")))
    }

    @Test func filesAlwaysQueue() {
        #expect(ShareRouting.route(textOnly: false, text: link, peer: peer, identity: identity) == .queue(.files))
    }

    @Test func longTextOrNoMessagesGoesAsAFile() {
        let long = String(repeating: "x", count: SharedText.maxMessageBytes + 1)
        #expect(ShareRouting.route(textOnly: true, text: long, peer: peer, identity: identity) == .queue(.asFile))
        var noText = peer
        noText.acceptsText = false
        #expect(ShareRouting.route(textOnly: true, text: link, peer: noText, identity: identity) == .queue(.asFile))
    }

    @Test func noDeviceChosen() {
        #expect(ShareRouting.route(textOnly: true, text: link, peer: nil, identity: identity) == .queue(.noDevice))
    }

    /// Owner's rule (2026-12-10): a device with no route is looked for from the sheet, a text that
    /// goes as a file is sent from the sheet as one; only what the sheet cannot handle goes to the
    /// app.
    @Test func sheetKeepsWhatItCanSend() {
        #expect(ShareRouting.sheetAction(for: .noRoute, chosen: true, appPhase: nil) == .lookForDevice)
        #expect(ShareRouting.sheetAction(for: .asFile, chosen: true, appPhase: nil) == .sendAsFile)
        #expect(ShareRouting.sheetAction(for: .busy, chosen: true, appPhase: nil) == .waitForApp)
        #expect(ShareRouting.sheetAction(for: .appReachable, chosen: true, appPhase: .grace) == .waitForApp)
    }

    @Test func sheetHandsTheAppOnlyWhatItCannotSend() {
        #expect(ShareRouting.sheetAction(for: .appReachable, chosen: true, appPhase: .foreground) == .toApp)
        for reason: QueueReason in [.files, .noDevice, .noIdentity, .localNetwork, .noPorts] {
            #expect(ShareRouting.sheetAction(for: reason, chosen: true, appPhase: nil) == .toApp)
        }
        // "Choose in Warp Transfer": a long text then routes as asFile, and still goes to the app.
        for reason: QueueReason in [.asFile, .noRoute, .noDevice] {
            #expect(ShareRouting.sheetAction(for: reason, chosen: false, appPhase: nil) == .toApp)
        }
    }

    @Test func deviceWithoutARoute() {
        var old = peer
        old.port = nil
        #expect(ShareRouting.route(textOnly: true, text: link, peer: old, identity: identity) == .queue(.noRoute))
    }

    @Test func noIdentityPublished() {
        #expect(ShareRouting.route(textOnly: true, text: link, peer: peer, identity: nil) == .queue(.noIdentity))
    }

    @Test func localNetworkNotSeenAllowed() {
        for state in [AppIdentity.LocalNetwork.unknown, .denied] {
            var identity = identity
            identity.localNetwork = state
            #expect(ShareRouting.route(textOnly: true, text: link, peer: peer, identity: identity) == .queue(.localNetwork))
        }
    }
}
