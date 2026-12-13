// SPDX-License-Identifier: MPL-2.0

import Foundation
import Security
import Testing
@testable import OutboxKit

@Suite struct AppGroupCodeTests {
    let appGroup = "ABCDE12345.com.streamx3.warptransfer.ios"
    let code = Data("MyHomeGroup".utf8)

    @Test func theAppsItemGivesItsCode() {
        #expect(AppGroupCode.interpret(status: errSecSuccess, accessGroup: appGroup, data: code) == .code("MyHomeGroup"))
    }

    /// Anything else means "leave it to the app", never the default code.
    @Test(arguments: [errSecItemNotFound, errSecMissingEntitlement, errSecInteractionNotAllowed, errSecAuthFailed,
                      errSecParam])
    func failuresAreUnavailable(_ status: OSStatus) {
        let outcome = AppGroupCode.interpret(status: status, accessGroup: appGroup, data: code)
        guard case .unavailable = outcome else {
            Issue.record("\(status) gave \(outcome)")
            return
        }
        #expect(outcome != .code("Warpinator"))
    }

    @Test func onlyTheAppsGroupCounts() {
        for group in ["ABCDE12345.com.streamx3.warptransfer.ios.share", "group.com.streamx3.warptransfer",
                      ".com.streamx3.warptransfer.ios", "ABCDE12345.com.streamx3.warptransfer.iosx", "com.streamx3.warptransfer.ios"] {
            guard case .unavailable = AppGroupCode.interpret(status: errSecSuccess, accessGroup: group, data: code) else {
                Issue.record("\(group) was accepted")
                continue
            }
        }
        guard case .unavailable = AppGroupCode.interpret(status: errSecSuccess, accessGroup: nil, data: code) else {
            Issue.record("no group was accepted")
            return
        }
    }

    @Test func emptyOrNonTextValuesAreUnavailable() {
        for data in [Data(), Data([0xFF, 0xFE, 0x80]), nil] {
            guard case .unavailable = AppGroupCode.interpret(status: errSecSuccess, accessGroup: appGroup, data: data) else {
                Issue.record("\(String(describing: data)) was accepted")
                continue
            }
        }
    }

    @Test func descriptionNeverShowsTheCode() {
        let outcome = AppGroupCode.Outcome.code("MyHomeGroup")
        #expect(!String(describing: outcome).contains("MyHomeGroup"))
        #expect(!"\(outcome)".contains("MyHomeGroup"))
    }
}
