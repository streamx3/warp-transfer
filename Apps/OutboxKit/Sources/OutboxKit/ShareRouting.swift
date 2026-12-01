// SPDX-License-Identifier: MPL-2.0

import Foundation

/// How the sheet sends a share: by itself, or through the outbox for the app.
public enum ShareRoute: Sendable, Equatable {
    /// A text or a link, sent from the sheet with `DirectNote`.
    case direct(DirectRoute)
    case queue(QueueReason)
}

/// Why a share goes through the outbox.
public enum QueueReason: String, Sendable, Equatable {
    /// Photos, videos or files: only the app can serve a transfer.
    case files
    /// The text goes as "Shared text.txt", which needs an Accept.
    case asFile
    /// "Choose in Warp Core (dev)".
    case noDevice
    /// The app has not seen the device in a way the sheet can use (`PeerEntry.directRoute`).
    case noRoute
    /// The app has not published its identity yet.
    case noIdentity
    /// The app has not seen the Local Network permission granted.
    case localNetwork
}

public enum ShareRouting {
    /// One path per share, decided once at Send. Pure.
    ///
    /// - Parameters:
    ///   - textOnly: no files were shared (a text or a link alone).
    ///   - peer: the chosen device; nil for "choose in the app".
    public static func route(textOnly: Bool, text: String, peer: PeerEntry?, identity: AppIdentity?) -> ShareRoute {
        guard textOnly else { return .queue(.files) }
        if SharedText.sendsAsFile(text, acceptsText: peer?.acceptsText ?? true) { return .queue(.asFile) }
        guard let peer else { return .queue(.noDevice) }
        guard let route = peer.directRoute else { return .queue(.noRoute) }
        guard let identity else { return .queue(.noIdentity) }
        guard identity.localNetwork == .allowed else { return .queue(.localNetwork) }
        return .direct(route)
    }
}
