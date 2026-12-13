# warp-transfer

A **third-party**, **Warpinator-compatible** implementation of local-network file transfer for
**macOS and iOS**, written in Swift: a shared core package, a command-line tool, and two SwiftUI
apps.

> **Not affiliated with Linux Mint or the Warpinator project.**
> This is an independent implementation by an unaffiliated developer. It is not endorsed by,
> sponsored by, or connected to Linux Mint or the official Warpinator developers in any way.
> "Warpinator" is used here only to describe protocol compatibility. For the official app, see
> [linuxmint/warpinator](https://github.com/linuxmint/warpinator).

## Status

Early development. The apps are called **Warp Transfer** (renamed from the placeholder "Warp Core (dev)" on 2026-12-02; bundle identifiers moved from `com.streamx3.warpcore.*` to `com.streamx3.warptransfer.*` on 2026-12-13, before any App Store Connect record).

| Piece | State |
|---|---|
| Wire schema (`Protos/warp_wire.proto`) | written from the spec; descriptor-identical to the deployed protocol |
| Crypto: group key, sealed-certificate envelope, certificate, zlib | done; tested against a certificate sealed by a real peer |
| Discovery (Bonjour), registration, TLS RPC, transfers | done; **interoperates with Warpinator 2.0.4** both ways (files, folders, symlinks, zlib on/off, text) |
| Receiver hardening | staged writes, path/symlink/mode/size checks; hostile-peer test suite |
| `warp` CLI | `run`, `send`, `text`, `peers`, `cert`, `identity` |
| macOS and iOS apps | first version; iOS app verified against a live peer in the Simulator |

## Layout

```
Protos/warp_wire.proto     our wire schema (MPL-2.0)
Sources/WarpWire/          code generated from it (Scripts/generate-wire.sh)
Sources/WarpCore/          the shared core: everything except UI
Sources/warp/              command-line tool
Tests/WarpCoreTests/       unit tests and golden fixtures
Apps/                      SwiftUI apps for macOS and iOS (XcodeGen project)
```

## Building

Requires Xcode 27 / Swift 6.1+. Minimum OS: macOS 15, iOS 18 (set by grpc-swift 2).

```sh
swift build
swift test
swift run warp --help
open Apps/WarpCore.xcodeproj     # schemes WarpCoreMac, WarpCoreiOS
```

The apps need Local Network access (macOS and iOS ask on first launch). For a device build, pick
your team under Signing & Capabilities. Interop testing against a real Warpinator: see
`Scripts/interop/README.md`.

## Provenance

The code is written from a behavioural specification of the Warpinator 2.x network protocol.
Only identifiers and constants that interoperability requires (service and method names, field
numbers and types, ports, DNS-SD keys) match the original implementation; no upstream source
code is used.

## License

[Mozilla Public License 2.0](LICENSE).
