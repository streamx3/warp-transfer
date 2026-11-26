// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import UniformTypeIdentifiers
import WarpCore
#if os(iOS)
import PhotosUI
#endif

/// One device: who it is, its transfers in both directions, and its text notes.
struct PeerDetail: View {
    @Environment(AppModel.self) private var model
    let peer: PeerSnapshot

    @State private var importing = false
    @State private var importTypes: [UTType] = [.item, .folder]
    #if os(macOS)
    @State private var dropTargeted = false
    #else
    @State private var pickingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var preparingPhotos = false
    #endif

    private var canSend: Bool { peer.state == .online }

    var body: some View {
        List {
            Section {
                PeerHeader(peer: peer)
            }

            Section("Transfers") {
                let transfers = model.transfers(with: peer.id)
                if transfers.isEmpty {
                    Text(canSend ? emptyTransfersHint : "Nothing sent or received yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(transfers) { transfer in
                    TransferRow(transfer: transfer)
                }
            }

            let notes = model.notes(with: peer.id)
            if peer.acceptsText || !notes.isEmpty {
                Section("Messages") {
                    ForEach(notes) { note in
                        NoteRow(note: note)
                    }
                    if peer.acceptsText {
                        NoteComposer(peer: peer.id, enabled: canSend)
                    }
                }
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        #endif
        .navigationTitle(peer.title)
        .toolbar { toolbar }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: importTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): model.send(urls, to: peer.id)
            case .failure(let error): model.report(error, title: "Could Not Open Files")
            }
        }
        #if os(macOS)
        .dropDestination(for: URL.self) { urls, _ in
            guard canSend, !urls.isEmpty else { return false }
            model.send(urls, to: peer.id)
            return true
        } isTargeted: { dropTargeted = $0 && canSend }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        #else
        .photosPicker(isPresented: $pickingPhotos,
                      selection: $photoItems,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { _, items in sendPhotos(items) }
        #endif
    }

    private var emptyTransfersHint: String {
        #if os(macOS)
        "Drop files or folders here, or use Send Files."
        #else
        "Use the Send menu to share files, folders, photos or videos."
        #endif
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            #if os(macOS)
            Button("Send Files…", systemImage: "paperplane") {
                importTypes = [.item, .folder]
                importing = true
            }
            .disabled(!canSend)
            .help(canSend ? "Choose files or folders to send" : "Available when the device is online")
            #else
            Menu {
                Button("Files…", systemImage: "doc") {
                    importTypes = [.item]
                    importing = true
                }
                Button("Folder…", systemImage: "folder") {
                    importTypes = [.folder]
                    importing = true
                }
                Button("Photos & Videos…", systemImage: "photo.on.rectangle") {
                    pickingPhotos = true
                }
            } label: {
                if preparingPhotos {
                    ProgressView()
                } else {
                    Label("Send", systemImage: "paperplane")
                }
            }
            .disabled(!canSend || preparingPhotos)
            #endif
        }
        ToolbarItem(placement: .secondaryAction) {
            Button("Clear Finished", systemImage: "checklist.checked") { model.clearFinished() }
                .disabled(!model.hasFinishedTransfers)
                .help("Remove every transfer that is no longer running")
        }
    }

    #if os(iOS)
    /// Photo-library items have no file to keep open, so they are copied to a temporary folder
    /// first; `OutgoingFiles` deletes the copies when the transfer is over.
    private func sendPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        photoItems = []
        preparingPhotos = true
        let peerID = peer.id
        Task {
            var urls: [URL] = []
            var failures = 0
            for item in items {
                if let file = try? await item.loadTransferable(type: PickedFile.self) {
                    urls.append(file.url)
                } else {
                    failures += 1
                }
            }
            preparingPhotos = false
            if !urls.isEmpty {
                model.send(urls, to: peerID, temporaryItems: urls.map { $0.deletingLastPathComponent() })
            }
            if failures > 0 {
                model.report("\(failures) of the selected items could not be read from the photo library.",
                             title: "Some Items Were Skipped")
            }
        }
    }
    #endif
}

struct PeerHeader: View {
    @Environment(AppModel.self) private var model
    let peer: PeerSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 34))
                    .foregroundStyle(peer.state == .online ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.title)
                        .font(.title2.weight(.semibold))
                    Text(peer.identityLine)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            PeerStateLabel(state: peer.state)
            if let detail = peer.state.detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("Address", value: peer.address ?? "Unknown")
                .textSelection(.enabled)
            if !peer.apiVersion.isEmpty {
                LabeledContent("Protocol version", value: peer.apiVersion)
            }
            if peer.isManual {
                LabeledContent("Added", value: "By address")
            }
            if peer.state != .online {
                Button("Reconnect", systemImage: "arrow.clockwise") { model.reconnect(peer.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

#if os(iOS)
/// A photo-library item copied out to a file we own.
struct PickedFile: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try copy($0) }
        FileRepresentation(importedContentType: .image) { try copy($0) }
        FileRepresentation(importedContentType: .item) { try copy($0) }
    }

    /// The received file is deleted when the closure returns, so copy it out.
    private static func copy(_ received: ReceivedTransferredFile) throws -> PickedFile {
        let folder = try OutgoingFiles.makeTemporaryFolder()
        let destination = folder.appending(path: received.file.lastPathComponent)
        try FileManager.default.copyItem(at: received.file, to: destination)
        return PickedFile(url: destination)
    }
}
#endif
