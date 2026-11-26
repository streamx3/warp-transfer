// SPDX-License-Identifier: MPL-2.0
//
// Warp Core (dev) for iOS and iPadOS. Third-party, Warpinator-compatible.
// Not affiliated with Linux Mint or the Warpinator developers.

import SwiftUI
import WarpCore

@main
struct WarpCoreiOSApp: App {
    @State private var model = AppModel()
    /// Read at the App level, this is the phase across all scenes.
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { model.start() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: model.enterBackground()   // session.suspend()
            case .active: model.enterForeground()       // session.resume()
            default: break
            }
        }
    }
}

struct SettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsForm(settings: model.settings)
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
