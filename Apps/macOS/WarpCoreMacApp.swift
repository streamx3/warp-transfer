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
        Button("Open Warp Transfer") { showWindow() }
            .keyboardShortcut("o")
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
