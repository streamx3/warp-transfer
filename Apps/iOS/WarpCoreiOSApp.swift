// SPDX-License-Identifier: MPL-2.0
//
// Warp Transfer for iOS and iPadOS. Third-party, Warpinator-compatible.
// Not affiliated with Linux Mint or the Warpinator developers.

import SwiftUI
import UIKit
import UserNotifications
import WarpCore

@main
struct WarpCoreiOSApp: App {
    @UIApplicationDelegateAdaptor(IOSAppDelegate.self) private var delegate
    /// Read at the App level, this is the phase across all scenes.
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(delegate.model)
                .task { delegate.model.start() }
                // "Send from Warp Transfer" in the share sheet: warptransfer://share?job=<id>.
                .onOpenURL { url in delegate.model.outbox?.openFromSheet(url) }
        }
        .onChange(of: scenePhase) { _, phase in
            let model = delegate.model
            model.setAppActive(phase == .active)
            switch phase {
            case .background: model.enterBackground()   // grace period, then session.suspend()
            case .active: model.enterForeground()       // session.resume() if it was suspended
            default: break
            }
        }
    }
}

/// Owns the model, so that it exists before any scene does: the system can launch the app in the
/// background to deliver a notification answer, and the delegate must be in place before launch
/// finishes.
@MainActor
final class IOSAppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()
    private let notificationResponder = NotificationResponder()

    func application(_ application: UIApplication,
                     willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        NotificationResponder.model = model
        UNUserNotificationCenter.current().delegate = notificationResponder
        Notifier.registerCategories()
        Notifier.removeStaleOffers()
        // Before anything can claim a share: sweeps what the last run left, then listens for
        // the share extension's signal.
        let outbox = OutboxCoordinator(model: model)
        model.attachOutbox(outbox)
        outbox.startObserving()
        return true
    }
}

struct SettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsScreen()
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}
