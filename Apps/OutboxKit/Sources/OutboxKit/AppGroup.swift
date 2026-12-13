// SPDX-License-Identifier: MPL-2.0

import Foundation

/// The App Group container that the app and the share extension both see.
///
/// Only this type knows the real location. Everything else takes its root directory as a
/// parameter, so tests can use a temporary directory.
public enum AppGroup {
    public static let identifier = "group.com.streamx3.warptransfer"

    /// `<container>/Library/Application Support/WarpTransfer`, created if missing.
    ///
    /// Only Library/Caches exists in a new container, so the rest is created here. Throws
    /// `.notProvisioned` when the group is missing from the signed entitlements, which is how the
    /// sheet tells "Sharing isn't set up" apart from a full disk.
    public static func root() throws(AppGroupError) -> URL {
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: identifier)
        else { throw .notProvisioned(identifier) }
        let root = container.appending(path: "Library/Application Support/WarpTransfer", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw .cannotCreate(path: root.path, reason: String(describing: error))
        }
        return root
    }
}

public enum AppGroupError: Error, Equatable, CustomStringConvertible {
    /// `containerURL` returned nil: the group is not in this build's entitlements.
    case notProvisioned(String)
    case cannotCreate(path: String, reason: String)

    public var description: String {
        switch self {
        case .notProvisioned(let group): "the App Group \(group) is not provisioned for this build"
        case .cannotCreate(let path, let reason): "could not create \(path): \(reason)"
        }
    }
}
