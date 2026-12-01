// swift-tools-version: 6.0
// SPDX-License-Identifier: MPL-2.0
//
// OutboxKit: the code shared by the iOS app and its share extension (WarpCoreShare).
// Foundation, Darwin and Security only, and safe to link into an app extension.
// Part of Warp Core (dev), a third-party, Warpinator-compatible app.
// Not affiliated with Linux Mint or the Warpinator developers.

import PackageDescription

let package = Package(
    name: "OutboxKit",
    platforms: [.iOS("18.0"), .macOS("15.0")],
    products: [
        .library(name: "OutboxKit", targets: ["OutboxKit"]),
    ],
    targets: [
        .target(name: "OutboxKit"),
        .testTarget(name: "OutboxKitTests", dependencies: ["OutboxKit"]),
    ]
)
