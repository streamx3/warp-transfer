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
