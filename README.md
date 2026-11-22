# warp-core

A **third-party**, **Warpinator-compatible** implementation of local-network file transfer:
a portable C++17 core library with a stable C interface, a command-line tool, and desktop apps.

> **Not affiliated with Linux Mint or the Warpinator project.**
> This is an independent implementation by an unaffiliated developer. It is not endorsed by,
> sponsored by, or connected to Linux Mint or the official Warpinator developers in any way.
> "Warpinator" is used here only to describe protocol compatibility. For the official app, see
> [linuxmint/warpinator](https://github.com/linuxmint/warpinator).

## Status

Early development — not usable yet. The protocol has been specified and validated against a live
Warpinator 2.0.4 peer (discovery, certificate exchange, and the file-transfer stream).

## Planned

- **Core library** — C++17 internally; a flat C interface plus a header-only C++ wrapper
- **`warp` CLI** — for scripting, headless machines, and interoperability testing
- **Qt app** for Windows and Linux
- Native **SwiftUI** apps for macOS and iOS live in a separate repository

## Provenance

The code is written from a behavioural specification of the Warpinator 2.x network protocol.
Only identifiers and constants that interoperability requires (service and method names, field
numbers, ports, DNS-SD keys) match the original implementation; no upstream source code is used.

## License

Not chosen yet.
