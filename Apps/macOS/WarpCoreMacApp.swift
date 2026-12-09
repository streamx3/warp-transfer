// SPDX-License-Identifier: MPL-2.0
//
// Warp Transfer for macOS. Third-party, Warpinator-compatible.
// Not affiliated with Linux Mint or the Warpinator developers.

import AppKit
import SwiftUI
import UserNotifications
import WarpCore

@main
struct WarpCoreMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Warp Transfer", id: "main") {
            RootView()
                .environment(delegate.model)
                .frame(minWidth: 680, minHeight: 440)
        }
        .defaultSize(width: 900, height: 600)
        .commands {
            SidebarCommands()
            ToolbarCommands()
            WarpCommands(model: delegate.model)
        }

        Settings {
            MacSettingsView()
                .environment(delegate.model)
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(delegate.model)
        } label: {
            MenuBarLabel()
                .environment(delegate.model)
        }
    }
}

/// Owns the model so that it exists before any scene, and stops the session cleanly on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private let notificationResponder = NotificationResponder()
    private var terminationReplied = false

    /// The notification delegate must be in place before launch finishes: a notification answer
    /// can be what launched the app.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NotificationResponder.model = model
        UNUserNotificationCenter.current().delegate = notificationResponder
        Notifier.registerCategories()
        Notifier.removeStaleOffers()
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [model] _ in
            MainActor.assumeIsolated { model.setAppActive(true) }
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [model] _ in
            MainActor.assumeIsolated { model.setAppActive(false) }
        }
        // Minimised, restored, covered, uncovered, closed: whether the device page can be seen.
        center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [model] _ in
            MainActor.assumeIsolated { model.mainWindowVisibilityChanged() }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.setAppActive(NSApplication.shared.isActive)
        model.start()
    }

    /// Keep receiving from the menu bar after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Lets the session withdraw its announcement and close connections, for at most two seconds,
    /// or ten while a send is under way: `stop()` then lets it finish delivering (up to its 5 s
    /// drain, a released send's settle and a second more, then 2 s for the servers to close).
    /// Cut shorter, the process exits with the connection open mid-send, and a receiver such as
    /// upstream deletes what it got.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let sending = model.transfers.values.contains { $0.direction == .outgoing && $0.state == .transferring }
        let cap: Duration = sending ? .seconds(10) : .seconds(2)
        Task {
            await model.shutdown()
            replyToTermination()
        }
        Task {
            try? await Task.sleep(for: cap)
            replyToTermination()
        }
        return .terminateLater
    }

    private func replyToTermination() {
        guard !terminationReplied else { return }
        terminationReplied = true
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }
}

struct MacSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                SettingsScreen()
            }
            Tab("Log", systemImage: "text.alignleft") {
                NavigationStack { LogView() }
            }
            Tab("About", systemImage: "info.circle") {
                AboutView()
            }
        }
        .frame(width: 560, height: 620)
    }
}

/// The menu bar icon. It is always on screen, so it also hands the model a way to reopen the main
/// window (for a tapped notification), which only a view's environment can provide.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // A Label, not a bare Image: VoiceOver reads the status item's name from it.
        Label("Warp Transfer",
              systemImage: model.needsAttention ? "arrow.left.arrow.right.circle.fill" : "arrow.left.arrow.right.circle")
            .accessibilityValue(model.needsAttention ? "Something is waiting for you" : "")
            .onAppear {
                let openWindow = openWindow
                model.showMainWindow = {
                    openWindow(id: "main")
                    NSApplication.shared.activate()
                }
            }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(statusLine)
        if model.pendingOfferCount > 0 {
            Button(model.pendingOfferCount == 1 ? "1 transfer is waiting for you" : "\(model.pendingOfferCount) transfers are waiting for you") {
                showWindow()
            }
        }
        if model.unseenReceivedCount > 0 {
            Button(model.unseenReceivedCount == 1 ? "1 new transfer received" : "\(model.unseenReceivedCount) new transfers received") {
                showWindow()
            }
        }
        if model.showsDefaultCodeWarning {
            Text("Default group code: network not protected")
        }
        if model.groupCodeSaveError != nil {
            Text("New group code not saved: previous one still in use")
        }
        Divider()
        // ⌘O is Send Files… in the app's menus; ⌘0 is Window ▸ Warp Transfer there too.
        Button("Open Warp Transfer") { showWindow() }
            .keyboardShortcut("0")
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",")
        Divider()
        Button("Quit Warp Transfer") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var statusLine: String {
        switch model.groupCodeStatus {
        case .loading: return "Waiting for the Keychain…"
        case .unreadable: return "Group code unavailable"
        case .ready: break
        }
        switch model.status {
        case .running:
            let online = model.onlineCount
            return online == 1 ? "Running · 1 device online" : "Running · \(online) devices online"
        case .starting: return "Starting…"
        case .stopped: return "Not running"
        case .localNetworkDenied: return "Local network access is off"
        case .failed: return "Stopped because of an error"
        }
    }

    private func showWindow() {
        openWindow(id: "main")
        NSApplication.shared.activate()
    }
}

// MARK: - Menu bar

/// Every action of the main window in the menu bar, so that Help ▸ Search (⇧⌘/) finds it. Items
/// that do not apply are disabled, not hidden. Device items act on the device whose page the main
/// window shows (`DeviceSelection`), and are disabled while no device page is in the key window.
///
/// Items that depend on the model are views of their own, each reading what it shows, so that
/// Observation updates every item when the model changes.
struct WarpCommands: Commands {
    let model: AppModel
    @FocusedValue(\.deviceSelection) private var selection
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            ConnectToAddressCommand(model: model, showWindow: showWindow)
            SendFilesCommand(model: model, selection: selection)
            Divider()
            Button("Show Download Folder") { NSWorkspace.shared.open(model.downloadDirectory) }
            StartServiceCommand(model: model)
        }
        CommandGroup(before: .sidebar) {
            DeviceListCommands(model: model)
            Divider()
        }
        CommandMenu("Device") {
            DeviceCommands(model: model, selection: selection)
        }
        // Replaced rather than added to, so the window is listed once, with ⌘0.
        CommandGroup(replacing: .singleWindowList) {
            Button("Warp Transfer", action: showWindow)
                .keyboardShortcut("0")
        }
    }

    private func showWindow() {
        openWindow(id: "main")
        NSApplication.shared.activate()
    }
}

/// The main window's page is covered by a sheet or a dialog, which its device commands must not
/// act behind. This also keeps ⌘⌫ (Forget Device…) away from the Connect sheet's text field.
@MainActor private func isPageCovered(_ model: AppModel) -> Bool {
    model.showsConnectSheet || model.forgetRequest != nil
}

/// The device of `selection`, if the model knows it.
@MainActor private func device(_ model: AppModel, _ selection: DeviceSelection?) -> PeerSnapshot? {
    selection.flatMap { model.peers[$0.peer] }
}

/// File ▸ Connect to Address… ⌘K, also with the main window closed: it opens the window with the
/// sheet on it.
private struct ConnectToAddressCommand: View {
    let model: AppModel
    let showWindow: () -> Void

    var body: some View {
        Button("Connect to Address…") {
            model.showsConnectSheet = true
            showWindow()
        }
        .keyboardShortcut("k")
        .disabled(!model.isRunning || model.showsConnectSheet)
    }
}

/// File ▸ Send Files… ⌘O, to the device whose page is shown.
private struct SendFilesCommand: View {
    let model: AppModel
    let selection: DeviceSelection?

    var body: some View {
        Button("Send Files…") { selection?.chooseFiles() }
            .keyboardShortcut("o")
            .disabled(device(model, selection)?.state != .online || isPageCovered(model))
    }
}

/// File ▸ Start Network Service: the status banner's Start and Try Again.
private struct StartServiceCommand: View {
    let model: AppModel

    var body: some View {
        Button("Start Network Service") { model.restart() }
            .disabled(!model.canStartService)
    }
}

/// View ▸ Refresh Devices ⌘R and Show Offline Devices.
private struct DeviceListCommands: View {
    let model: AppModel

    var body: some View {
        Button("Refresh Devices") { Task { await model.refreshDevices() } }
            .keyboardShortcut("r")
            .disabled(!model.isRunning)
        Toggle("Show Offline Devices", isOn: Binding(get: { model.pendingSettings.showOfflineDevices },
                                                     set: { model.setShowsOfflineDevices($0) }))
            .disabled(model.groupCodeStatus != .ready)
    }
}

/// The Device menu, for the device whose page is shown. Accept, Decline and Stop act on what
/// their titles name, as drawn: an offer that arrives later is never included. They have no
/// shortcut: accepting files should not be a reflex keystroke.
private struct DeviceCommands: View {
    let model: AppModel
    let selection: DeviceSelection?

    var body: some View {
        let peer = device(model, selection)
        let covered = isPageCovered(model)
        let offers = peer.map { model.waitingOffers(from: $0.id) } ?? []
        let running = peer.map { model.stoppableTransfers(with: $0.id) } ?? []

        Button("Send Message") { selection?.focusMessage() }
            .disabled(peer?.state != .online || peer?.acceptsText != true || covered)
        Divider()
        let offerIDs = offers.map(\.id)
        Button(Self.title(offers, one: "Accept", all: { "Accept All \($0) Offers" }, none: "Accept Offer")) {
            for id in offerIDs { model.accept(id) }
        }
        .disabled(offers.isEmpty || covered)
        Button(Self.title(offers, one: "Decline", all: { "Decline All \($0) Offers" }, none: "Decline Offer")) {
            for id in offerIDs { model.decline(id) }
        }
        .disabled(offers.isEmpty || covered)
        let runningIDs = running.map(\.id)
        // A send still waiting for Accept is cancelled, as its row says.
        let stop = running.count == 1 && running[0].state == .waitingForPermission ? "Cancel" : "Stop"
        Button(Self.title(running, one: stop, all: { "Stop All \($0) Transfers" }, none: "Stop Transfer")) {
            for id in runningIDs { model.cancel(id) }
        }
        .disabled(running.isEmpty || covered)
        Divider()
        // For every device, as the toolbar's Clear Finished.
        Button("Clear Finished Transfers") { model.clearFinished() }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!model.hasFinishedTransfers)
        Divider()
        // Not while a transfer with the device runs or ends: reconnecting closes its channel,
        // which cuts a receive and fails the offers waiting (`AppModel.reconnectBlocker`).
        Button("Reconnect") { if let peer { model.reconnect(peer.id) } }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(peer.map { model.reconnectBlocker($0.id) != nil } ?? true)
        Button("Forget Device…") { if let peer { model.requestForget(peer.id) } }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(peer.map { !model.canForget($0.id) } ?? true || covered)
    }

    /// "Accept “holiday.jpg”" for one, "Accept All 3 Offers" for several, "Accept Offer" for none.
    static func title(_ transfers: [TransferSnapshot], one: String, all: (Int) -> String, none: String) -> String {
        switch transfers.count {
        case 0: none
        case 1: "\(one) “\(shortened(transfers[0].title))”"
        case let n: all(n)
        }
    }

    /// At most 40 characters, the middle given up first, as the rows truncate.
    static func shortened(_ title: String, limit: Int = 40) -> String {
        guard title.count > limit else { return title }
        let head = (limit - 1) / 2
        return "\(title.prefix(head))…\(title.suffix(limit - 1 - head))"
    }
}
