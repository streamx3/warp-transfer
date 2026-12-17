<!-- SPDX-License-Identifier: MPL-2.0 -->

# Warp Transfer: macOS and iOS apps

Native SwiftUI apps on top of the `WarpCore` package in the repository root.

> Third-party, Warpinator-compatible. Not affiliated with Linux Mint or the Warpinator developers.

| Target | Platform | Bundle ID |
|---|---|---|
| `WarpCoreMac` | macOS 15.0+ | `com.streamx3.warptransfer.ios` (shared with the iOS app: one App Store record, universal purchase) |
| `WarpCoreiOS` | iOS / iPadOS 18.0+ (iPhone and iPad) | `com.streamx3.warptransfer.ios` |
| `WarpCoreShare` | share extension, embedded in `WarpCoreiOS` | `com.streamx3.warptransfer.ios.share` |

The iOS app and its share extension share the App Group `group.com.streamx3.warptransfer` (the
outbox, see `OutboxKit/`). The extension also reads the app's group code in place: its
`keychain-access-groups` lists the app's own application-identifier group, and it never writes
the item. The app lists no keychain group, so its default group stays its application identifier.
Signing for a device registers both App IDs and the group on your team (`-allowProvisioningUpdates`,
with Xcode signed in to the account).

## Layout

```
Apps/
  project.yml              XcodeGen spec: the source of truth for the project
  WarpCore.xcodeproj       generated from project.yml and committed, so you can just open it
  Shared/                  SwiftUI code used by both targets
    AppModel.swift         owns the WarpSession and the single event-consuming task
    Notifier.swift         local notifications (offers with Accept/Decline, received, messages)
    AppSettings.swift      settings, persistence (Keychain + UserDefaults), download folder
    OutgoingFiles.swift    keeps outgoing files readable until the transfer is done
    Keychain.swift         generic-password item for the group code
    Formatting.swift       labels, colours and formatting for the core's types
    Views/                 device list, device detail, transfer rows, settings, banners...
  macOS/                   app entry, Settings scene, menu-bar extra, Info.plist, entitlements
  iOS/                     app entry + delegate (scene phase → grace/suspend/resume), settings sheet,
                           OutboxCoordinator (sends what the share extension queued)
  ShareExtension/          the share sheet target: stages shares; sends texts and links itself,
                           files via the outbox
  OutboxKit/               system frameworks only (no WarpCore), shared by the app and the extension
  Icon/                    the app icon: the owner's original, and the Icon Composer document
  Config/                  Signing*.xcconfig: include your git-ignored Signing.local.xcconfig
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

## Build numbers

The iOS app and the Mac app each have a build counter, raised by one on every build, from Xcode or
`xcodebuild` alike: the `WarpCoreiOS` and `WarpCoreMac` schemes run `Scripts/build-number.sh next
ios|mac` before building. It writes the number to the git-ignored
`Config/BuildNumber.<platform>.xcconfig`, which `Signing.xcconfig` and `SigningMac.xcconfig`
include, so the app and its share extension carry the same number. The version
(`MARKETING_VERSION`) is set by hand in `project.yml`.

Each number is logged with the commit (and whether the tree had changes), the time, the
configuration, the platform and the build switches:

```sh
Scripts/build-number.sh show ios 83    # where iOS build 83 came from
Scripts/build-number.sh show mac       # the last ten Mac builds
Scripts/build-number.sh current ios    # the last number given out
```

Counters and logs live in `~/Library/Application Support/Warp Transfer Builds/` (or
`$WT_BUILD_STATE`), outside the repository, so a clean checkout does not start again at 1. A
build that did not run the pre-action (the `WarpCoreShare` scheme on its own, for example) keeps
the last number written, or the project's 0.

## Signing

Automatic signing. Personal settings go in `Apps/Config/Signing.local.xcconfig`, which is
git-ignored and included (when present) by the committed `Config/Signing.xcconfig` (iOS) and
`Config/SigningMac.xcconfig` (macOS), so they survive `xcodegen generate` and never land in a
commit:

```
DEVELOPMENT_TEAM = ABCDE12345
// optional: sign the Mac app with your team too instead of ad hoc
MAC_CODE_SIGN_IDENTITY = Apple Development
```

- **macOS** is signed ad hoc by default ("Sign to Run Locally"), so it builds and runs on this Mac
  without a team. It still runs inside the App Sandbox.
- **iOS** needs a team to run on a device. The simulator and `CODE_SIGNING_ALLOWED=NO` builds work
  without one.

**Keychain on ad-hoc builds.** The group code lives in the Keychain. The data-protection keychain
needs a signing team, so ad-hoc macOS builds fall back to the login keychain. Each rebuild changes
the ad-hoc signature, so macOS may ask once per build whether "Warp Transfer" may read its own
item. Click *Always Allow*. Signing the Mac app with a team (`MAC_CODE_SIGN_IDENTITY` above)
gives it one identity across builds; the item the ad-hoc build saved may ask once more after the
switch.

## Behaviour notes

- **One event consumer.** `AppModel.start()` starts the only task that iterates
  `WarpSession.events`. Every view reads `AppModel`; nothing else talks to the session.
- **Settings** apply through `WarpSession.update(configuration:)`. Toggles apply at once; text
  fields apply on Return, on *Apply*, or when Settings closes. The group code is kept in the
  Keychain (generic password, service `com.streamx3.warptransfer.group-code`) and is never logged.
  With the default code "Warpinator", the app shows a warning and keeps auto-accept off.
- **Download folder.** On macOS the default is `~/Downloads`
  (`files.downloads.read-write`). A folder chosen in Settings is kept as a security-scoped bookmark
  and stays open for the life of the process. On iOS it is the app's Documents folder, which
  appears in the Files app (`UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`).
- **Host name.** On macOS the app advertises the Bonjour local host name (System Configuration),
  not `HostName.current()`, which blocked the main thread at launch. See `API-NOTES.md`. In the
  iOS Simulator it advertises the simulated device's name ("iPhone-15-Simulator"), not the Mac's
  kernel host name; a real iPhone or iPad advertises "iOS-device".
- **Device rows.** Each device shows a symbol for its kind, its own name (the user's full name
  for upstream and the macOS app, "iPhone"/"iPad" for the iOS app), and under it which machine
  it is: "host · type", e.g. "thinkbook · Linux" or "MacBook-Pro-2 · MacBook". A part that only
  repeats the name is left out. Our apps state their kind in the DNS-SD TXT key `device-type`
  (this port's addition; upstream ignores it). For upstream the kind is guessed from how
  python-zeroconf announces it, and for a Windows default host name ("DESKTOP-…") from that name;
  the device page then says "Probably Linux" and why. When the advertised host name is a
  placeholder ("iOS-device"), the host shown is the one in the device's SRV record
  ("Andrews-iPhone"). The rules live in WarpCore (`DeviceType`, `DeviceNames`, `PeerSnapshot`);
  the share sheet shows what the app rendered into peers.json. The address, account name and
  protocol version are on the device page only.
- **Local Network permission.** The first launch triggers the system prompt
  (`NSLocalNetworkUsageDescription`, `NSBonjourServices = _warpinator._tcp`). If devices stay at
  "Connecting…", or none appear after a while, or the service fails, a banner points at the
  Local Network setting. This is a guess: the core does not report a denial directly.
- **iOS lifecycle.** The app-level `scenePhase` drives the session. On `background` the app
  stays reachable for a **20-second grace period** (`AppModel.backgroundGrace`) inside a
  `UIApplication` background task, so a transfer or message that arrives just after the user
  switched apps still lands and is announced. Then it calls `suspend()` (goodbyes go out, servers
  stop) and ends the task. iOS grants roughly 30 seconds in all, with no guarantee; if it runs
  out early, the expiration handler queues the suspend and ends the task at once. Each grace
  period owns its own task; a queued end only ends the task it was queued for. `active` during
  the grace period just cancels it; after a suspend it calls `resume()`. At the suspend, offer
  notifications are withdrawn (the offers die with the session) and a receive still running is
  announced as stopped. (Keeping a user-started transfer alive for minutes would need iOS 26's
  `BGContinuedProcessingTask`; not done yet.)
- **Notifications** (`Notifier.swift`). Posted only when the user cannot already see the thing.
  "On screen" means: that device is selected and known, the app is frontmost, and (macOS) the
  device window is open, not minimised and not fully covered. It is **not** taken from the page's
  `onAppear`/`onDisappear`: in a collapsed `NavigationSplitView` on iOS 27.2 every page opened
  after the first Back gets both at once while it stays on screen, whereas the List selection
  goes to nil on Back. An offer still waiting 0.75 s after it arrived (so not auto-accepted) gets
  *Accept* / *Decline* buttons; on iOS *Accept* opens the app (the transfer runs only while the
  app does). Received items, a failed receive and text messages get plain notifications; tapping
  one opens that device (closing any sheet over it). Offer notifications are withdrawn as soon as
  the offer is answered, withdrawn or dies with a suspend, and any left by an earlier run are
  removed at launch. Opening a device removes what **this run** posted about it; text
  notifications from an earlier run stay, since they are the only copy of those messages.
  Permission is asked once, at launch; if it is denied the device list still shows everything.
  Lock-screen previews fall back to generic text when previews are hidden. The delegate
  (`NotificationResponder`) is installed by the app delegate before launch finishes.
- **Device-list badge** counts offers waiting for an answer, unread messages, and transfers
  received (or failed) while their device's page was not on screen. Opening the page clears the
  last two. On macOS the menu-bar icon fills in while anything is waiting.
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
