// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpCore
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

    static let defaultPort: UInt16 = 42000
    static let defaultAuthPort: UInt16 = 42001

    /// The shipped default code, which protects nothing. The session refuses to auto-accept with it.
    var usesDefaultGroupCode: Bool { GroupKey(code: groupCode).isInsecureDefault }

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

    func configuration(hostname: String, downloadDirectory: URL) -> WarpConfiguration {
        WarpConfiguration(groupCode: groupCode,
                          displayName: displayName,
                          hostname: hostname,
                          port: port,
                          authPort: authPort,
                          downloadDirectory: downloadDirectory,
                          autoAccept: autoAccept,
                          overwriteExisting: overwriteExisting,
                          preferCompression: preferCompression)
    }
}

/// Persists `AppSettings`: the group code in the Keychain, everything else in `UserDefaults`.
@MainActor
struct SettingsStore {
    let defaults: UserDefaults
    private let groupCodeItem = KeychainItem(service: "com.streamx3.warpcore.group-code", account: "group-code")

    private enum Key {
        static let displayName = "app.displayName"
        static let autoAccept = "app.autoAccept"
        static let overwriteExisting = "app.overwriteExisting"
        static let preferCompression = "app.preferCompression"
        static let port = "app.port"
        static let authPort = "app.authPort"
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> AppSettings {
        let name = defaults.string(forKey: Key.displayName) ?? ""
        return AppSettings(
            groupCode: groupCodeItem.read() ?? GroupKey.insecureDefaultCode,
            displayName: name.isEmpty ? AppSettings.defaultDisplayName : name,
            autoAccept: defaults.object(forKey: Key.autoAccept) as? Bool ?? false,
            overwriteExisting: defaults.object(forKey: Key.overwriteExisting) as? Bool ?? false,
            preferCompression: defaults.object(forKey: Key.preferCompression) as? Bool ?? true,
            port: port(Key.port) ?? AppSettings.defaultPort,
            authPort: port(Key.authPort) ?? AppSettings.defaultAuthPort)
    }

    /// Writes what changed. Throws only when the Keychain refuses the group code.
    func save(_ new: AppSettings, previous: AppSettings) throws {
        if new.groupCode != previous.groupCode {
            try groupCodeItem.write(new.groupCode)
        }
        defaults.set(new.displayName, forKey: Key.displayName)
        defaults.set(new.autoAccept, forKey: Key.autoAccept)
        defaults.set(new.overwriteExisting, forKey: Key.overwriteExisting)
        defaults.set(new.preferCompression, forKey: Key.preferCompression)
        defaults.set(Int(new.port), forKey: Key.port)
        defaults.set(Int(new.authPort), forKey: Key.authPort)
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
