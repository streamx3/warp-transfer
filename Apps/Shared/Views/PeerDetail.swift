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

    /// The composer's text field has focus.
    @FocusState private var composing: Bool
    /// Note rows currently on screen, to tell whether a new note can be seen.
    @State private var visibleNotes: Set<UUID> = []
    /// An incoming note arrived below the visible area while the user was not composing.
    @State private var newNoteBelow = false

    private var canSend: Bool { peer.state == .online }

    var body: some View {
        let notes = model.notes(with: peer.id)
        ScrollViewReader { proxy in
            List {
                Section {
                    PeerHeader(peer: peer)
                }

                #if os(iOS)
                if let outbox = model.outbox {
                    OutboxSection(outbox: outbox, peer: peer.id)
                }
                #endif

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

                if !notes.isEmpty {
                    Section("Messages") {
                        ForEach(notes) { note in
                            NoteRow(note: note)
                                .onAppear {
                                    visibleNotes.insert(note.id)
                                    if note.id == notes.last?.id { newNoteBelow = false }
                                }
                                .onDisappear { visibleNotes.remove(note.id) }
                        }
                    }
                }
            }
            #if os(macOS)
            .listStyle(.inset)
            #else
            .listStyle(.insetGrouped)
            #endif
            // Pinned under the list rather than inside it, so it stays reachable however many
            // transfers and notes pile up above.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if peer.acceptsText || newNoteBelow {
                    VStack(spacing: 0) {
                        Divider()
                        if newNoteBelow {
                            Button("New message", systemImage: "arrow.down.circle") {
                                scrollToNewestNote(notes, proxy)
                            }
                            .buttonStyle(.borderless)
                            .font(.callout)
                            .padding(.top, 6)
                        }
                        if peer.acceptsText {
                            NoteComposer(peer: peer.id, enabled: canSend, focus: $composing)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                    }
                    .background(.bar)
                }
            }
            // Bring the conversation into view when the user takes part in it. An incoming note
            // while they are elsewhere in the list only raises "New message": jumping the list
            // could move an Accept or Decline button out from under the pointer.
            .onChange(of: notes.last?.id) { _, newest in
                guard let newest, let note = notes.last, note.id == newest else { return }
                if note.direction == .outgoing || composing {
                    scrollToNewestNote(notes, proxy)
                } else {
                    DispatchQueue.main.async {
                        if !visibleNotes.contains(newest) { newNoteBelow = true }
                    }
                }
            }
            .onChange(of: composing) { _, focused in
                if focused { scrollToNewestNote(notes, proxy) }
            }
        }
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

    /// Scrolls after the current update, so a row added in this update is laid out first.
    private func scrollToNewestNote(_ notes: [NoteItem], _ proxy: ScrollViewProxy) {
        newNoteBelow = false
        guard let newest = notes.last?.id else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(newest, anchor: .bottom) }
        }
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
        let machine = peer.machineLine
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                // Hidden from VoiceOver, as in the list: the Device row says the type in words.
                Image(systemName: peer.symbolName)
                    .font(.system(size: 34))
                    .foregroundStyle(peer.state == .online ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.title)
                        .font(.title2.weight(.semibold))
                    if !machine.isEmpty {
                        Text(machine)
                            .foregroundStyle(.secondary)
                    }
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
            if let type = peer.deviceType {
                LabeledContent("Device", value: type.detail)
                if let reason = type.reason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let host = peer.shownHost {
                LabeledContent("Host name", value: host)
                    .textSelection(.enabled)
            }
            if !peer.userName.isEmpty {
                LabeledContent("Account", value: TerminalText.sanitized(peer.userName))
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
