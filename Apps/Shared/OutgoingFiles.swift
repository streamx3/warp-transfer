// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpCore

/// Keeps the files behind each outgoing offer readable for as long as the core may read them.
///
/// `WarpSession.send` returns once the offer is delivered, but the data is read later, when the
/// peer accepts, and again if a failed or stopped transfer is retried. So for every send we:
///
/// 1. call `startAccessingSecurityScopedResource()` on each URL (file importer results are
///    security-scoped; dropped files and our own temporary copies are not, and the call is a no-op),
/// 2. retain those URLs under the transfer's `TransferID` once `send` returns, and
/// 3. stop access (and delete any temporary copies) when the transfer can no longer read them:
///    it finished, was cancelled or declined, or was removed from the list.
///
/// Failed and stopped outgoing transfers keep their access because Retry re-reads the files.
/// iOS photo-library picks have no URL to keep open, so they are copied into a temporary folder
/// first (`temporaryItems`) and deleted on release.
struct OutgoingFiles {
    struct Grant: Sendable {
        let accessed: [URL]
        let temporaryItems: [URL]

        /// Opens security scopes now; call `end()` exactly once.
        static func begin(_ urls: [URL], temporaryItems: [URL] = []) -> Grant {
            Grant(accessed: urls.filter { $0.startAccessingSecurityScopedResource() },
                  temporaryItems: temporaryItems)
        }

        func end() {
            for url in accessed { url.stopAccessingSecurityScopedResource() }
            for item in temporaryItems { try? FileManager.default.removeItem(at: item) }
        }
    }

    private var grants: [TransferID: Grant] = [:]

    mutating func hold(_ grant: Grant, for id: TransferID) {
        grants[id]?.end()
        grants[id] = grant
    }

    mutating func release(_ id: TransferID) {
        grants.removeValue(forKey: id)?.end()
    }

    /// Whether an outgoing transfer in `state` will never read its files again.
    static func isDone(_ state: TransferState) -> Bool {
        switch state {
        case .finished, .finishedWithWarning, .cancelledBySender, .cancelledByReceiver: true
        case .calculating, .waitingForPermission, .transferring: false
        case .failed, .stoppedBySender, .stoppedByReceiver: false   // Retry needs them
        }
    }

    // MARK: Temporary copies (iOS photo picks)

    static var temporaryRoot: URL {
        FileManager.default.temporaryDirectory.appending(path: "Outgoing", directoryHint: .isDirectory)
    }

    /// A fresh, empty folder for one copied item, so its file name can stay as it was.
    static func makeTemporaryFolder() throws -> URL {
        let folder = temporaryRoot.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Copies from an earlier run are useless: no transfer can refer to them any more.
    static func removeLeftovers() {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }
}
