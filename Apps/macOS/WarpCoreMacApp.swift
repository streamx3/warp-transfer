// SPDX-License-Identifier: MPL-2.0
//
// Warp Core (dev) for macOS. Third-party, Warpinator-compatible.
// Not affiliated with Linux Mint or the Warpinator developers.

import AppKit
import SwiftUI
import WarpCore

@main
struct WarpCoreMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Warp Core (dev)", id: "main") {
            RootView()
                .environment(delegate.model)
                .frame(minWidth: 680, minHeight: 440)
        }
        .defaultSize(width: 900, height: 600)

        Settings {
            MacSettingsView()
                .environment(delegate.model)
        }

        MenuBarExtra("Warp Core (dev)", systemImage: "arrow.left.arrow.right.circle") {
            MenuBarContent()
                .environment(delegate.model)
        }
    }
}

/// Owns the model so that it exists before any scene, and stops the session cleanly on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var terminationReplied = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
    }

    /// Keep receiving from the menu bar after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Lets the session withdraw its announcement and close connections, for at most two seconds.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.shutdown()
            replyToTermination()
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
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
        if model.showsDefaultCodeWarning {
            Text("Default group code: network not protected")
        }
        if model.groupCodeSaveError != nil {
            Text("New group code not saved: previous one still in use")
        }
        Divider()
        Button("Open Warp Core (dev)") { showWindow() }
            .keyboardShortcut("o")
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",")
        Divider()
        Button("Quit Warp Core (dev)") { NSApplication.shared.terminate(nil) }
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
