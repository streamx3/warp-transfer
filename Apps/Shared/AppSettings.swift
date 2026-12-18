// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpCore
#if os(iOS)
import OutboxKit
#endif
#if os(macOS)
import SystemConfiguration
#else
import UIKit
#endif

/// The host name to advertise.
///
/// `HostName.current()` reads `ProcessInfo.hostName`, which on macOS does a blocking `NSHost`
/// resolve. Inside the sandbox, with the Local Network prompt unanswered, that froze the main thread
/// at launch for about 35 seconds. The Bonjour local host name from System Configuration is the
/// same kind of label and needs no lookup, so use it on macOS. See API-NOTES.md.
enum DeviceHostName {
    static func current() -> String {
        #if os(macOS)
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String?,
           !local.isEmpty,
           local.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) {
            return String(local.prefix(63))
        }
        #endif
        return HostName.current()
    }
}

/// The user-editable settings. The download folder lives in `DownloadLocation`, because on macOS
/// it carries a security scope rather than being a plain value.
struct AppSettings: Equatable, Sendable {
    var groupCode: String
    var displayName: String
    var autoAccept: Bool
    var overwriteExisting: Bool
    var preferCompression: Bool
    var port: UInt16
    var authPort: UInt16
    /// App only, not part of the session's configuration: whether the device list keeps devices
    /// that left the network (`AppModel.visiblePeers`).
    var showOfflineDevices: Bool
    /// Settings ▸ Experimental: listen, announce and dial on VPN interfaces too. Off by default,
    /// and of no effect while the group code is the default (`networkScope`).
    var allowsVPN = false
    /// Likewise for the cellular interface (iOS only; macOS never sets it).
    var allowsCarrier = false

    static let defaultPort: UInt16 = 42000
    static let defaultAuthPort: UInt16 = 42001

    /// The shipped default code, which protects nothing. The session refuses to auto-accept with it.
    var usesDefaultGroupCode: Bool { GroupKey(code: groupCode).isInsecureDefault }

    /// The networks the session may use: the local network, plus those the user allowed, unless
    /// the group code is the default (the core applies that rule too: `allowedNetworkScope`).
    var networkScope: NetworkScope {
        guard !usesDefaultGroupCode else { return .local }
        #if os(iOS)
        return NetworkScope(allowsVPN: allowsVPN, allowsCarrier: allowsCarrier)
        #else
        return NetworkScope(allowsVPN: allowsVPN, allowsCarrier: false)
        #endif
    }

    @MainActor
    static var defaultDisplayName: String {
        #if os(macOS)
        let full = NSFullUserName()
        return full.isEmpty ? NSUserName() : full
        #else
        // "iPhone" / "iPad" unless the app holds the user-assigned-device-name entitlement.
        return UIDevice.current.name
        #endif
    }

    /// `autoAcceptDevices`: the devices whose page has "Accept automatically" on, which the app
    /// keeps apart from these settings (`SettingsStore.loadAutoAcceptDevices`).
    func configuration(hostname: String, downloadDirectory: URL,
                       autoAcceptDevices: Set<ConnectID> = []) -> WarpConfiguration {
        var configuration = WarpConfiguration(groupCode: groupCode,
                          displayName: displayName,
                          hostname: hostname,
                          port: port,
                          authPort: authPort,
                          downloadDirectory: downloadDirectory,
                          autoAccept: autoAccept,
                          autoAcceptPeers: autoAcceptDevices,
                          overwriteExisting: overwriteExisting,
                          preferCompression: preferCompression,
                          networkScope: networkScope)
        configuration.linkHistory = Platform.linkHistoryURL
        return configuration
    }

    /// These settings with every field that `edited` changed relative to `base` taken from
    /// `edited`, and every other field left alone. Settings are saved as such patches, so an edit
    /// made against an out-of-date copy cannot put that copy's other values back.
    func merging(_ edited: AppSettings, since base: AppSettings) -> AppSettings {
        var out = self
        if edited.groupCode != base.groupCode { out.groupCode = edited.groupCode }
        if edited.displayName != base.displayName { out.displayName = edited.displayName }
        if edited.autoAccept != base.autoAccept { out.autoAccept = edited.autoAccept }
        if edited.overwriteExisting != base.overwriteExisting { out.overwriteExisting = edited.overwriteExisting }
        if edited.preferCompression != base.preferCompression { out.preferCompression = edited.preferCompression }
        if edited.port != base.port { out.port = edited.port }
        if edited.authPort != base.authPort { out.authPort = edited.authPort }
        if edited.showOfflineDevices != base.showOfflineDevices { out.showOfflineDevices = edited.showOfflineDevices }
        if edited.allowsVPN != base.allowsVPN { out.allowsVPN = edited.allowsVPN }
        if edited.allowsCarrier != base.allowsCarrier { out.allowsCarrier = edited.allowsCarrier }
        // The default code protects nothing, so the session refuses auto-accept with it anyway,
        // and stays on the local network; going back to it turns both off for good, so that a
        // new code later does not quietly make the device visible outside again.
        if out.usesDefaultGroupCode {
            out.autoAccept = false
            out.allowsVPN = false
            out.allowsCarrier = false
        }
        return out
    }
}

/// Persists `AppSettings`: the group code in the Keychain, everything else in `UserDefaults`.
///
/// The Keychain half is not touched here: reading or writing it can wait on a system dialog, so
/// `AppModel` does that off the main thread through `groupCodeItem`.
@MainActor
struct SettingsStore {
    let defaults: UserDefaults
    /// Where "Allow sharing over VPN / carrier network" are kept: on iOS the App Group's defaults,
    /// which the share sheet reads (`SheetSettings`), else `defaults`.
    let scopeDefaults: UserDefaults
    /// The iOS share extension reads this item in place: keep it in step with `AppGroupCode`
    /// (OutboxKit), and keep it in the app's default access group.
    let groupCodeItem = KeychainItem(service: "com.streamx3.warptransfer.group-code", account: "group-code")

    private enum Key {
        static let displayName = "app.displayName"
        static let autoAccept = "app.autoAccept"
        static let overwriteExisting = "app.overwriteExisting"
        static let preferCompression = "app.preferCompression"
        static let port = "app.port"
        static let authPort = "app.authPort"
        static let showOfflineDevices = "app.showOfflineDevices"
        #if os(iOS)
        static let allowsVPN = SheetSettings.allowsVPNKey
        static let allowsCarrier = SheetSettings.allowsCarrierKey
        #else
        static let allowsVPN = "allowSharingOverVPN"
        static let allowsCarrier = "allowSharingOverCarrier"
        #endif
        static let autoAcceptDevices = "app.autoAcceptDevices"
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        #if os(iOS)
        scopeDefaults = SheetSettings.defaults ?? defaults
        #else
        scopeDefaults = defaults
        #endif
    }

    /// Everything but the group code, which is left at the default until the Keychain is read.
    func loadWithoutGroupCode() -> AppSettings {
        let name = defaults.string(forKey: Key.displayName) ?? ""
        return AppSettings(
            groupCode: GroupKey.insecureDefaultCode,
            displayName: name.isEmpty ? AppSettings.defaultDisplayName : name,
            autoAccept: defaults.object(forKey: Key.autoAccept) as? Bool ?? false,
            overwriteExisting: defaults.object(forKey: Key.overwriteExisting) as? Bool ?? false,
            preferCompression: defaults.object(forKey: Key.preferCompression) as? Bool ?? true,
            port: port(Key.port) ?? AppSettings.defaultPort,
            authPort: port(Key.authPort) ?? AppSettings.defaultAuthPort,
            showOfflineDevices: defaults.object(forKey: Key.showOfflineDevices) as? Bool ?? false,
            allowsVPN: scopeDefaults.bool(forKey: Key.allowsVPN),
            allowsCarrier: scopeDefaults.bool(forKey: Key.allowsCarrier))
    }

    /// Writes everything but the group code.
    func saveWithoutGroupCode(_ new: AppSettings) {
        defaults.set(new.displayName, forKey: Key.displayName)
        defaults.set(new.autoAccept, forKey: Key.autoAccept)
        defaults.set(new.overwriteExisting, forKey: Key.overwriteExisting)
        defaults.set(new.preferCompression, forKey: Key.preferCompression)
        defaults.set(Int(new.port), forKey: Key.port)
        defaults.set(Int(new.authPort), forKey: Key.authPort)
        defaults.set(new.showOfflineDevices, forKey: Key.showOfflineDevices)
        scopeDefaults.set(new.allowsVPN, forKey: Key.allowsVPN)
        scopeDefaults.set(new.allowsCarrier, forKey: Key.allowsCarrier)
    }

    /// The devices whose offers are accepted without asking ("Accept automatically" on a
    /// device's page), by device id. Kept apart from `AppSettings`, whose settings form and
    /// patches have nothing to do with them.
    func loadAutoAcceptDevices() -> Set<ConnectID> {
        Set((defaults.stringArray(forKey: Key.autoAcceptDevices) ?? []).map(ConnectID.init(rawValue:)))
    }

    func saveAutoAcceptDevices(_ devices: Set<ConnectID>) {
        defaults.set(devices.map(\.rawValue).sorted(), forKey: Key.autoAcceptDevices)
    }

    private func port(_ key: String) -> UInt16? {
        (defaults.object(forKey: key) as? Int).flatMap { UInt16(exactly: $0) }.flatMap { $0 == 0 ? nil : $0 }
    }
}

/// Where received items go.
///
/// macOS: `~/Downloads` by default (the `files.downloads.read-write` entitlement covers it), or a
/// folder picked in an open panel, remembered as a security-scoped bookmark whose access stays
/// open for the life of the process.
///
/// iOS: the app's Documents folder, which `UIFileSharingEnabled` exposes in the Files app.
@MainActor
final class DownloadLocation {
    private(set) var url: URL
    private var accessed: URL?
    private let defaults: UserDefaults
    private static let bookmarkKey = "app.downloadBookmark"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        url = Self.defaultURL
        #if os(macOS)
        if let data = defaults.data(forKey: Self.bookmarkKey), let resolved = openBookmark(data) {
            url = resolved
        }
        #endif
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static var defaultURL: URL {
        #if os(macOS)
        // Inside the sandbox this is a symlink in the container; resolve it to the real folder.
        URL.downloadsDirectory.resolvingSymlinksInPath()
        #else
        URL.documentsDirectory
        #endif
    }

    var isDefault: Bool { url.standardizedFileURL == Self.defaultURL.standardizedFileURL }

    #if os(macOS)
    /// Remembers a folder the user picked in an open panel.
    func change(to newURL: URL) throws {
        let data = try newURL.bookmarkData(options: .withSecurityScope,
                                           includingResourceValuesForKeys: nil,
                                           relativeTo: nil)
        endAccess()
        defaults.set(data, forKey: Self.bookmarkKey)
        url = openBookmark(data) ?? newURL
    }

    func resetToDefault() {
        endAccess()
        defaults.removeObject(forKey: Self.bookmarkKey)
        url = Self.defaultURL
    }

    private func openBookmark(_ data: Data) -> URL? {
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: data,
                                      options: .withSecurityScope,
                                      relativeTo: nil,
                                      bookmarkDataIsStale: &stale),
              resolved.startAccessingSecurityScopedResource()
        else { return nil }
        accessed = resolved
        if stale, let fresh = try? resolved.bookmarkData(options: .withSecurityScope,
                                                         includingResourceValuesForKeys: nil,
                                                         relativeTo: nil) {
            defaults.set(fresh, forKey: Self.bookmarkKey)
        }
        return resolved
    }

    private func endAccess() {
        accessed?.stopAccessingSecurityScopedResource()
        accessed = nil
    }
    #endif
}
