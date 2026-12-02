// swift-tools-version: 6.1
// SPDX-License-Identifier: MPL-2.0
//
// SheetSend: the iOS share sheet sending a share of files itself, with a short-lived session of
// its own on the app's ports (vault 18.10, step 2, X1). No UIKit and no UIApplication, so it is
// safe to link into an app extension; the extension keeps the platform glue (its activity, the
// host's events, the screens).
// Part of Warp Transfer, a third-party, Warpinator-compatible app.
// Not affiliated with Linux Mint or the Warpinator developers.

import PackageDescription

let package = Package(
    name: "SheetSend",
    platforms: [.iOS("18.0"), .macOS("15.0")],
    products: [
        .library(name: "SheetSend", targets: ["SheetSend"]),
    ],
    dependencies: [
        // Named, so that the product reference below holds whatever the checkout's folder is called.
        .package(name: "warp-transfer", path: "../.."),
        .package(path: "../OutboxKit"),
    ],
    targets: [
        .target(
            name: "SheetSend",
            dependencies: [
                .product(name: "WarpCore", package: "warp-transfer"),
                .product(name: "OutboxKit", package: "OutboxKit"),
            ]
        ),
        .testTarget(
            name: "SheetSendTests",
            dependencies: [
                "SheetSend",
                .product(name: "WarpCore", package: "warp-transfer"),
                .product(name: "OutboxKit", package: "OutboxKit"),
            ]
        ),
    ]
)
