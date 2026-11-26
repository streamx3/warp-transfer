<!-- SPDX-License-Identifier: MPL-2.0 -->

# Warp Core (dev): macOS and iOS apps

Native SwiftUI apps on top of the `WarpCore` package in the repository root. **Warp Core (dev)**
is a placeholder name.

> Third-party, Warpinator-compatible. Not affiliated with Linux Mint or the Warpinator developers.

| Target | Platform | Bundle ID |
|---|---|---|
| `WarpCoreMac` | macOS 15.0+ | `com.streamx3.warpcore.mac` |
| `WarpCoreiOS` | iOS / iPadOS 18.0+ (iPhone and iPad) | `com.streamx3.warpcore.ios` |

## Layout

```
Apps/
  project.yml              XcodeGen spec: the source of truth for the project
  WarpCore.xcodeproj       generated from project.yml and committed, so you can just open it
  Shared/                  SwiftUI code used by both targets
    AppModel.swift         owns the WarpSession and the single event-consuming task
    AppSettings.swift      settings, persistence (Keychain + UserDefaults), download folder
    OutgoingFiles.swift    keeps outgoing files readable until the transfer is done
    Keychain.swift         generic-password item for the group code
    Formatting.swift       labels, colours and formatting for the core's types
    Views/                 device list, device detail, transfer rows, settings, banners...
  macOS/                   app entry, Settings scene, menu-bar extra, Info.plist, entitlements
  iOS/                     app entry (scene phase → suspend/resume), settings sheet, Info.plist
  API-NOTES.md             gaps and questions found while building against WarpCore
```

`Info.plist` and the `.entitlements` file are **generated** from `project.yml`. Edit them there.

## Regenerate, build, run

```sh
brew install xcodegen               # once
cd Apps && xcodegen generate        # after any change to project.yml or adding/removing files
```

Open `Apps/WarpCore.xcodeproj` in Xcode, choose the `WarpCoreMac` or `WarpCoreiOS` scheme and
press Run. From the command line:

```sh
# macOS: builds and runs as is (ad-hoc signed)
xcodebuild -project Apps/WarpCore.xcodeproj -scheme WarpCoreMac -destination 'platform=macOS' build

# iOS, compile only (no team needed)
xcodebuild -project Apps/WarpCore.xcodeproj -scheme WarpCoreiOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Apps/WarpCore.xcodeproj -scheme WarpCoreiOS \
  -destination 'generic/platform=iOS Simulator' build
```

The first build resolves the package's dependencies (gRPC Swift, SwiftNIO and so on), which
takes a few minutes.

## Signing

Both targets use **automatic signing with no team** (`DEVELOPMENT_TEAM = ""`).

- **macOS** is signed ad-hoc (`CODE_SIGN_IDENTITY = "-"`, "Sign to Run Locally"), so it builds
  and runs on this Mac without a team. It still runs inside the App Sandbox.
- **iOS** needs a team to run on a device. The simulator and `CODE_SIGNING_ALLOWED=NO` builds work
  without one.

To pick a team, either:

1. set `DEVELOPMENT_TEAM: ABCDE12345` under `settings.base` in `project.yml`, delete the macOS
   target's `CODE_SIGN_IDENTITY: "-"` line, and run `xcodegen generate` again (this survives
   regeneration), or
2. choose the team in Xcode under *Signing & Capabilities* for each target, and for the Mac
   target change *Signing Certificate* from "Sign to Run Locally" to "Development". The next
   `xcodegen generate` overwrites this.

**Keychain on ad-hoc builds.** The group code lives in the Keychain. The data-protection keychain
needs a signing team, so ad-hoc macOS builds fall back to the login keychain. Each rebuild changes
the ad-hoc signature, so macOS may ask once per build whether "Warp Core (dev)" may read its own
item. Click *Always Allow*. This goes away once a team is set.

## Behaviour notes

- **One event consumer.** `AppModel.start()` starts the only task that iterates
  `WarpSession.events`. Every view reads `AppModel`; nothing else talks to the session.
- **Settings** apply through `WarpSession.update(configuration:)`. Toggles apply at once; text
  fields apply on Return, on *Apply*, or when Settings closes. The group code is kept in the
  Keychain (generic password, service `com.streamx3.warpcore.group-code`) and is never logged.
  With the default code "Warpinator", the app shows a warning and keeps auto-accept off.
- **Download folder.** On macOS the default is `~/Downloads`
  (`files.downloads.read-write`). A folder chosen in Settings is kept as a security-scoped bookmark
  and stays open for the life of the process. On iOS it is the app's Documents folder, which
  appears in the Files app (`UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`).
- **Host name.** On macOS the app advertises the Bonjour local host name (System Configuration),
  not `HostName.current()`, which blocked the main thread at launch. See `API-NOTES.md`.
- **Local Network permission.** The first launch triggers the system prompt
  (`NSLocalNetworkUsageDescription`, `NSBonjourServices = _warpinator._tcp`). If devices stay at
  "Connecting…", or none appear after a while, or the service fails, a banner points at the
  Local Network setting. This is a guess: the core does not report a denial directly.
- **iOS lifecycle.** The app-level `scenePhase` drives the session: `background` calls
  `suspend()` (inside a short background task so the goodbyes go out), and `active` calls
  `resume()`. Transfers running when the app is backgrounded are not kept alive.
- **macOS.** Closing the window keeps the app running in the menu bar, so it can still receive.
  Quitting stops the session, waiting at most two seconds.

### Security-scoped access for outgoing files

`send(_:to:)` returns once the offer is delivered, but the core reads the files later, when the
peer accepts, and again on Retry. The apps **keep access open** rather than copying:

1. `startAccessingSecurityScopedResource()` is called on every URL before `send`. File-importer
   URLs are security-scoped. Dropped files and our own temporary copies are not, and the call is
   a harmless no-op for them.
2. When `send` returns its `TransferID`, the URLs are retained under that ID (`OutgoingFiles`).
3. Access stops when the outgoing transfer can no longer read them: **finished**, **finished with
   a warning**, **cancelled** or **declined**, or when the transfer is **removed** from the list.
   **Failed** and **stopped** transfers keep access, because Retry re-reads the files. If `send`
   throws, access stops at once.

The exception is the iOS photo library. Picked photos and videos have no file to keep open, so
each one is copied into `tmp/Outgoing/<uuid>/` first and deleted on the same release rule.
Leftovers from earlier runs are removed at launch.

Copying everything to a temporary folder on iOS was rejected: it doubles storage and delays the
offer for large videos and folders, and the access-retention path is needed on macOS anyway.
