// SPDX-License-Identifier: MPL-2.0

import Foundation
import OutboxKit
import UniformTypeIdentifiers

/// What one shared attachment is. Decided from its registered types, before anything loads.
enum ItemKind: Sendable, Equatable {
    case image, movie, file, link, text

    /// The kind of a staged file, from its type: a JPEG from Files counts as a photo too.
    init(uti: String?) {
        let type = uti.flatMap(UTType.init)
        if type?.conforms(to: .image) == true {
            self = .image
        } else if type?.conforms(to: .movie) == true {
            self = .movie
        } else {
            self = .file
        }
    }

    var isMedia: Bool { self == .image || self == .movie }
}

/// One attachment and how to read it.
struct PlannedItem {
    enum Source {
        /// `loadFileRepresentation` of this type: the copy happens inside its handler.
        case fileRepresentation(NSItemProvider, UTType)
        /// A provider holding only a file URL.
        case fileURL(NSItemProvider)
        /// A web URL, sent as "title\nURL".
        case link(NSItemProvider, title: String?)
        case text(NSItemProvider)
        /// Text the host put on the item itself, with no attachment.
        case inlineText(String)
    }

    let kind: ItemKind
    let source: Source
    let suggestedName: String?
}

/// What loading one item produced.
enum CollectedItem: Sendable {
    case file(OutboxJob.File)
    case text(String)
}

enum CollectError: Error {
    case noSpace
    case unreadable(String)
}

/// Reads shared attachments into the job's staging folder, one at a time.
///
/// Media is never read into memory: every file is copied by OutboxKit inside the provider's
/// handler, as a clone where the volume allows. That matters because the provider deletes its
/// file when the handler returns.
@MainActor
enum ItemCollector {
    // MARK: Planning

    static func plan(_ items: [NSExtensionItem]) -> [PlannedItem] {
        var planned: [PlannedItem] = []
        for item in items {
            let attachments = item.attachments ?? []
            let contentText = item.attributedContentText?.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = nonEmpty(contentText) ?? nonEmpty(item.attributedTitle?.string)
            for provider in attachments {
                let types = provider.registeredContentTypes
                // The name's shape, not the name: spikes S3 and S6 check what Files and Photos send.
                let name = switch provider.suggestedName {
                case nil: "none"
                case let name? where looksLikeFileName(name): "with extension"
                default: "bare"
                }
                if let entry = classify(provider, types: types, title: title) {
                    Diagnostics.log.notice("item \(String(describing: entry.kind), privacy: .public): \(types.map(\.identifier), privacy: .public), name \(name, privacy: .public)")
                    planned.append(entry)
                } else {
                    Diagnostics.log.notice("item skipped: \(types.map(\.identifier), privacy: .public), name \(name, privacy: .public)")
                }
            }
            if attachments.isEmpty, let text = nonEmpty(contentText) {
                planned.append(PlannedItem(kind: .text, source: .inlineText(text), suggestedName: nil))
            }
        }
        return planned
    }

    private static func classify(_ provider: NSItemProvider, types: [UTType], title: String?) -> PlannedItem? {
        let name = provider.suggestedName
        func has(_ type: UTType) -> Bool { types.contains { $0.conforms(to: type) } }
        // Registered types come highest fidelity first: the first one is the original, and a
        // PDF that also offers a rendered page goes as the PDF.
        let primary = types.first { !isIncidental($0) }
        let imageType = originalImageType(types)
        // A Live Photo also carries its video in a bundle; the owner chose the still only.
        let isLivePhoto = has(.livePhoto) || types.contains { $0.identifier == livePhotoBundle }

        if isLivePhoto, let imageType {
            return PlannedItem(kind: .image, source: .fileRepresentation(provider, imageType), suggestedName: name)
        }
        if let primary, primary.conforms(to: .movie) {
            return PlannedItem(kind: .movie, source: .fileRepresentation(provider, primary), suggestedName: name)
        }
        if let primary, primary.conforms(to: .image), let imageType {
            return PlannedItem(kind: .image, source: .fileRepresentation(provider, imageType), suggestedName: name)
        }

        let dataTypes = types.filter { $0.conforms(to: .data) || $0.conforms(to: .directory) }
        let hasURL = has(.url)
        // Plain text, unless it is a file: a type no string has (Markdown, source code), or a
        // name such as notes.txt. A long one still goes as a file (`load`).
        if has(.plainText), !hasURL, dataTypes.allSatisfy({ stringTypes.contains($0) }), !looksLikeFileName(name) {
            return PlannedItem(kind: .text, source: .text(provider), suggestedName: name)
        }
        // A web link: a URL that is not a file URL, with nothing but text beside it.
        if types.contains(where: { $0.conforms(to: .url) && !$0.conforms(to: .fileURL) }),
           dataTypes.allSatisfy({ $0.conforms(to: .url) || $0.conforms(to: .text) }) {
            return PlannedItem(kind: .link, source: .link(provider, title: title), suggestedName: name)
        }
        if let fileType = dataTypes.first(where: { !isIncidental($0) }) ?? dataTypes.first(where: { !$0.conforms(to: .url) }) {
            return PlannedItem(kind: ItemKind(uti: fileType.identifier), source: .fileRepresentation(provider, fileType),
                               suggestedName: name)
        }
        if has(.fileURL) {
            return PlannedItem(kind: .file, source: .fileURL(provider), suggestedName: name)
        }
        return nil
    }

    private static let livePhotoBundle = "com.apple.live-photo-bundle"

    /// What a string or an attributed string registers. Any other plain-text type means a file.
    /// UIKit's NSAttributedString offers RTFD (a package) and flat RTFD besides UTF-8 text; it
    /// goes as its text, which `load` reads with `loadObject(ofClass: String.self)`. An RTFD
    /// document from Files has no plain-text type, or a name with an extension, so it stays a file.
    private static let stringTypes: Set<UTType> = [.plainText, .utf8PlainText, .utf16PlainText,
                                                   .utf16ExternalPlainText, .text, .rtf, .rtfd, .flatRTFD,
                                                   .html]

    /// Types that say nothing about which representation is the original: links, a Live Photo's
    /// own types, abstract ones that name no format, and private or undeclared ones (Photos may
    /// add its own thumbnails).
    private static func isIncidental(_ type: UTType) -> Bool {
        type.conforms(to: .url) || type.conforms(to: .livePhoto) || type.identifier == livePhotoBundle
            || abstractTypes.contains(type) || type.isDynamic || type.identifier.hasPrefix("com.apple.private.")
    }

    private static let abstractTypes: Set<UTType> = [.item, .content, .data, .image, .movie, .audiovisualContent,
                                                     .compositeContent]

    /// The original as the provider lists it, so a PNG, GIF or RAW stays one. A JPEG listed
    /// before a HEIC is taken for the compatible copy: Photos stores the HEIC.
    private static func originalImageType(_ types: [UTType]) -> UTType? {
        let images = types.filter { $0.conforms(to: .image) && !isIncidental($0) }
        guard let first = images.first else { return nil }
        if first == .jpeg, let heic = images.first(where: { $0 == .heic }) { return heic }
        return first
    }

    /// "notes.txt" is a file name; "My note" and a sentence ending in "e.g." are not.
    private static func looksLikeFileName(_ name: String?) -> Bool {
        guard let name else { return false }
        let ext = (name as NSString).pathExtension
        // Any item, not only data: "Notes.rtfd" names a package.
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext, conformingTo: .item) else { return false }
        return !type.isDynamic
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    // MARK: Loading

    /// Loads one item into the staging folder of `job`. `progress` gets the provider's Progress,
    /// if the load has one worth showing.
    static func load(_ item: PlannedItem, into job: UUID, outbox: Outbox,
                     progress: (Progress) -> Void) async throws -> CollectedItem {
        let name = item.suggestedName
        switch item.source {
        case .fileRepresentation(let provider, let type):
            return try await withCheckedThrowingContinuation { continuation in
                let loading = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                    // The file is deleted when this handler returns: copy it here.
                    guard let url else {
                        continuation.resume(throwing: error ?? CollectError.unreadable(type.identifier))
                        return
                    }
                    continuation.resume(with: Result {
                        .file(try store(url, suggestedName: name, uti: type.identifier, into: job, outbox: outbox))
                    })
                }
                progress(loading)
            }

        case .fileURL(let provider):
            return try await withCheckedThrowingContinuation { continuation in
                let loading = provider.loadObject(ofClass: URL.self) { url, error in
                    guard let url, url.isFileURL else {
                        continuation.resume(throwing: error ?? CollectError.unreadable("file URL"))
                        return
                    }
                    continuation.resume(with: Result { .file(try storeFileURL(url, suggestedName: name, into: job, outbox: outbox)) })
                }
                progress(loading)
            }

        case .link(let provider, let title):
            return try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, error in
                    guard let url else {
                        continuation.resume(throwing: error ?? CollectError.unreadable("URL"))
                        return
                    }
                    if url.isFileURL {
                        continuation.resume(with: Result { .file(try storeFileURL(url, suggestedName: name, into: job, outbox: outbox)) })
                    } else {
                        continuation.resume(returning: .text(SharedText.linkMessage(title: title, url: url)))
                    }
                }
            }

        case .text(let provider):
            // Not `loadFileRepresentation`: for a string a host registered the older way, that
            // gives an archived property list, not the text.
            return try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadObject(ofClass: String.self) { text, error in
                    guard let text else {
                        continuation.resume(throwing: error ?? CollectError.unreadable("text"))
                        return
                    }
                    // A long one goes as a file in any case (`SharedText`). Stored now, under its
                    // name if it has one, so the sheet never holds it in an editor.
                    if text.utf8.count > SharedText.maxMessageBytes {
                        continuation.resume(with: Result {
                            .file(try storeText(text, suggestedName: name ?? SharedText.fileName, into: job, outbox: outbox))
                        })
                    } else {
                        continuation.resume(returning: .text(text))
                    }
                }
            }

        case .inlineText(let text):
            return .text(text)
        }
    }

    // MARK: Copying (any thread)

    /// Writes `text` into the job, as "Shared text.txt" unless named: for text beside files, a
    /// long text, or a device that does not take messages. A bare name gets ".txt".
    nonisolated static func storeText(_ text: String, suggestedName: String = SharedText.fileName,
                                      into job: UUID, outbox: Outbox) throws -> OutboxJob.File {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: SharedText.fileName, directoryHint: .notDirectory)
        try Data(text.utf8).write(to: file)
        return try store(file, suggestedName: suggestedName, uti: UTType.utf8PlainText.identifier,
                         into: job, outbox: outbox)
    }

    /// Out of space: our own check, a provider's error (Photos fetching an iCloud video, say) or
    /// a copy's ENOSPC, possibly as the underlying error.
    nonisolated static func isOutOfSpace(_ error: any Error) -> Bool {
        if case CollectError.noSpace = error { return true }
        if case OutboxError.posix(_, _, let code) = error { return code == ENOSPC }
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 8 {
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return true }
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) { return true }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// Copies `source` into the job after checking for room. Called inside provider handlers.
    nonisolated private static func store(_ source: URL, suggestedName: String?, uti: String?,
                                          into job: UUID, outbox: Outbox) throws -> OutboxJob.File {
        guard outbox.hasRoom(forBytes: byteCount(of: source), copying: source) else { throw CollectError.noSpace }
        let name = try outbox.addItem(copying: source, suggestedName: suggestedName, into: job)
        let stored = outbox.itemsURL(job, in: .staging).appending(path: name)
        return OutboxJob.File(name: name, bytes: byteCount(of: stored), uti: uti)
    }

    /// A file URL from another app may be security-scoped.
    nonisolated private static func storeFileURL(_ url: URL, suggestedName: String?,
                                                 into job: UUID, outbox: Outbox) throws -> OutboxJob.File {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        return try store(url, suggestedName: suggestedName, uti: type?.identifier, into: job, outbox: outbox)
    }

    /// A file's size, or the total of the regular files in a folder. Links are not followed.
    nonisolated static func byteCount(of url: URL) -> UInt64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard values.isDirectory == true else { return UInt64(max(values.fileSize ?? 0, 0)) }
        var total: UInt64 = 0
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        while let entry = walker?.nextObject() as? URL {
            guard let entryValues = try? entry.resourceValues(forKeys: keys), entryValues.isRegularFile == true else { continue }
            total &+= UInt64(max(entryValues.fileSize ?? 0, 0))
        }
        return total
    }
}
