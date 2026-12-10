// SPDX-License-Identifier: MPL-2.0

import Foundation
import OutboxKit
import Testing

/// "Finish in Warp Transfer" (owner, 2026-12-10): off unless the user turns it on.
struct SheetSettingsTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "SheetSettingsTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test func offByDefault() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!SheetSettings.finishesInApp(defaults))
        #expect(!SheetSettings.finishesInApp(nil))
    }

    @Test func onOnceTheUserTurnsItOn() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SheetSettings.finishInAppKey)
        #expect(SheetSettings.finishesInApp(defaults))
        defaults.set(false, forKey: SheetSettings.finishInAppKey)
        #expect(!SheetSettings.finishesInApp(defaults))
    }

    @Test func theKeyIsStable() {
        // The app writes it and the sheet reads it: a rename would silently turn the setting off.
        #expect(SheetSettings.finishInAppKey == "finishInAppAfterSheet")
    }
}
