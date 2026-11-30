<!-- SPDX-License-Identifier: MPL-2.0 -->

# WarpCore API notes from the app side

Gaps, surprises and questions found while building the SwiftUI apps against the `WarpSession`
facade at commit `e3585f7` ("WarpSession public API (stubbed)"). The apps work around each
item without touching `Sources/`. Ordered by importance.

## 1. `HostName.current()` blocks and can return another machine's name (bug)

`HostName.current()` reads `ProcessInfo.processInfo.hostName`. On macOS that goes through
`-[NSHost name]`, then `-[NSHost blockingResolveUntil:]`: a reverse lookup of every local address.

What happened in the sandboxed, ad-hoc signed app on first launch, with the Local Network prompt
still unanswered:

- The **main thread was blocked for about 35 seconds** inside `AppModel.init` (confirmed with
  `sample`: `HostName.current()` → `NSHost blockingResolveUntil:` → `semaphore_wait`). No window
  appeared until it returned. On iOS, a stall like this at launch gets the app killed by the
  watchdog.
- The call itself **triggered the Local Network prompt**, before `start()` was even called.
- The name it returned was **not this Mac's**. It was a Windows-style `DESKTOP-…` name from a
  reverse lookup, and the persisted `ConnectID` took that prefix. `scutil --get LocalHostName`
  returns `MacBook-Pro-2`.

`WarpConfiguration.init` evaluates `HostName.current()` as a default argument, so any caller that
omits `hostname:` hits this.

**App workaround:** `DeviceHostName.current()` in `Shared/AppSettings.swift` uses
`SCDynamicStoreCopyLocalHostName` on macOS (no network I/O) and passes `hostname:` explicitly. It
falls back to `HostName.current()` only when that returns nothing. iOS still calls
`HostName.current()`. A stall there has not been observed, but it was not tested on a device.

**Suggestion for the core:** never call `ProcessInfo.hostName`. On macOS use
`SCDynamicStoreCopyLocalHostName`. On iOS use `gethostname()` without resolving, then the
existing `"localhost"` → `"iOS-device"` fallback. Consider dropping the default argument so
callers have to choose.

## 2. No explicit "Local Network permission denied" signal

`DiscoveryEvent.failed(code:what:)` exists internally and its doc mentions the privacy refusal,
but nothing public separates "permission denied" from other failures. The app guesses:
`ServiceStatus.failed`, peers stuck in `.connecting` / `.unreachable` for 20 s with none
reachable, or 30 s of `.running` with no peers at all.

**Suggestion:** a distinct `ServiceStatus` (or `WarpEvent`) case such as
`.localNetworkDenied`, raised on `kDNSServiceErr_PolicyDenied` (-65570) or the
`NWConnection`/socket equivalent.

## 3. Snapshot types have no public initialisers

`PeerSnapshot`, `TransferSnapshot` and `TextNote` have only internal memberwise initialisers.
Consequences:

- SwiftUI previews and UI fixtures cannot construct them, so the apps ship without previews.
- The app cannot add a sent note to its own list as a `TextNote`. It mirrors the type as
  `NoteItem`.

**Suggestion:** public memberwise initialisers, or `static func preview…` fixtures in a separate
`WarpCoreTesting` / `WarpCorePreview` product.

## 4. Event semantics the app had to assume

| Question | What the app does |
|---|---|
| Does `sendText` emit `.text(note)` with `direction == .outgoing`? (`TextNote.direction` suggests yes.) | After `sendText` returns, it adds a local echo unless a matching outgoing note already arrived. A later echo replaces the local one. No duplicates either way. |
| Do `remove(_:)` and `clearFinished()` emit `.transferRemoved`? | Removes locally at once, so either behaviour works. |
| Can `.transfer` events for a new outgoing offer arrive before `send` returns its `TransferID`? | Assumed yes. After `send` returns, the app checks the latest state and releases file access if the transfer already ended. |
| Does `connect(toAddress:)` with a bare IP use 42001? | The sheet's help text says so. |
| After `stop()` and `start()` (the banner's "Try Again"), does the session re-emit all peers? | Assumed yes. The app keeps the old peer dictionary until new events arrive. |

## 5. File access lifetime for outgoing transfers

The app keeps security scopes open until an outgoing transfer is finished, cancelled, declined or
removed. Failed and stopped transfers keep them, because `retry(_:)` re-reads the files.
Questions:

- Does the core hold the original `URL` values, or re-create URLs from paths? Either works,
  because the sandbox extension is process-wide once consumed, but it should not try to resolve
  bookmarks itself.
- `retry` on a transfer whose files were deleted or moved surfaces as `.failed(String)`, which the
  app shows in place. Fine as is.

## 6. iOS background behaviour

`scenePhase == .background` now starts a 20-second grace period inside a `UIApplication`
background task; the app calls `suspend()` when it ends. The grace period lives in the app, so
the core needs nothing new for it. Open items:

- `suspend()` → `stop()` → `failActiveTransfers("Stopped")` reports our own suspension with the
  same `.failed(String)` as any other failure. The app tells them apart by its own phase. A
  distinct state (or reason enum) would be cleaner.
- `stop()` drops connections without emitting peer events, so rows look online while suspended.
- Finishing a *user-started* transfer in the background for minutes would need iOS 26's
  `BGContinuedProcessingTask`, which wants real progress reports; the snapshot's
  `bytesTransferred` is enough for that.

## 7. Smaller items

- **`update(configuration:)` frequency.** The app calls it on every applied settings change
  (toggles apply immediately) and serialises the calls. Please make it a no-op for fields that do
  not need a restart (`autoAccept`, `overwriteExisting`, `preferCompression`, `downloadDirectory`)
  rather than restarting the servers.
- **`userName` on iOS.** `NSUserName()` is `mobile`, so peers show `mobile@<host>`. The app leaves
  the default for now. Consider an empty `userName` on iOS, or using the display name.
- **`accept(_:)` is non-throwing.** An offer flagged `insufficientSpace` can still be accepted; the
  app shows the flag in red and leaves the decision to the user. If the core refuses, it should
  surface as `.failed(reason)`.
- **`PeerSnapshot.apiVersion`.** Shown as "Protocol version" when non-empty.
- **`TransferSnapshot.savedItems`.** "Show in Finder" (macOS) and "Open" (iOS, Quick Look) appear
  only when it is non-empty.
