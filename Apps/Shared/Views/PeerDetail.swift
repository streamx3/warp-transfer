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

                Section {
                    Toggle("Accept automatically", isOn: autoAcceptBinding)
                        .disabled(autoAcceptFixed != nil)
                } footer: {
                    Text(autoAcceptFooter)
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
        .focusedSceneValue(\.deviceSelection, selection)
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

    /// What "Accept automatically" is held at, whatever is stored for this device: on while the
    /// global setting covers every device, off while the default group code is in use (the
    /// session then accepts nothing by itself). Nil when the toggle is the user's.
    private var autoAcceptFixed: Bool? {
        if model.settings.autoAccept { return true }
        if model.groupCodeStatus == .ready, model.settings.usesDefaultGroupCode { return false }
        return nil
    }

    private var autoAcceptBinding: Binding<Bool> {
        let model = model, id = peer.id
        return Binding(get: { autoAcceptFixed ?? model.autoAcceptDevices.contains(id) },
                       set: { model.setAutoAccept($0, for: id) })
    }

    private var autoAcceptFooter: String {
        switch autoAcceptFixed {
        case true?: "“Accept transfers from all devices automatically” is on in Settings, so it covers every device."
        case false?: "Auto-accept stays off while the default group code is in use."
        case nil: "Files from this device are saved without asking."
        }
    }

    private var emptyTransfersHint: String {
        #if os(macOS)
        "Drop files or folders here, or use Send Files."
        #else
        "Use the Send menu to share files, folders, photos or videos."
        #endif
    }

    #if os(macOS)
    private func chooseFiles() {
        importTypes = [.item, .folder]
        importing = true
    }

    /// What the menu bar's device commands act on (`WarpCommands`).
    private var selection: DeviceSelection {
        DeviceSelection(peer: peer.id, chooseFiles: chooseFiles, focusMessage: { composing = true })
    }
    #endif

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        #if os(macOS)
        // One group, so that the order is fixed and "+" is last and at the trailing edge, as when
        // no device is selected (RootView). Clear Finished is in it rather than in
        // `.secondaryAction`. The labels are short so that, with the device's name kept as the
        // toolbar title, Icon and Text mode fits at the window's minimum width without an
        // overflow menu (checked 2026-12-09 in an off-screen probe with the sidebar at its
        // 300 pt cap). Without the title the group moved to the leading edge of the detail
        // column, so "+" jumped between left and right with and without a device. The full names
        // stay in the menu bar, the tooltips and VoiceOver.
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Send…", systemImage: "paperplane", action: chooseFiles)
                .accessibilityLabel("Send Files…")
                .disabled(!canSend)
                .help(canSend ? "Send Files…: choose files or folders to send"
                              : "Send Files…: available when the device is online")
            Button("Clear", systemImage: "checklist.checked") { model.clearFinished() }
                .accessibilityLabel("Clear Finished")
                .disabled(!model.hasFinishedTransfers)
                .help("Clear Finished: remove every transfer that is no longer running")
            ConnectToAddressButton()
        }
        #else
        ToolbarItem(placement: .primaryAction) {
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
        }
        ToolbarItem(placement: .secondaryAction) {
            Button("Clear Finished", systemImage: "checklist.checked") { model.clearFinished() }
                .disabled(!model.hasFinishedTransfers)
                .help("Remove every transfer that is no longer running")
        }
        #endif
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
    /// "to it 42 MB/s · from it 30 MB/s" (`LinkSpeed`), nil without history.
    @State private var linkSpeed: String?

    /// What `linkSpeed` depends on: the device's address, how many of its transfers have ended,
    /// and this device's own addresses.
    private var linkSpeedKey: String {
        let ended = model.transfers(with: peer.id).count { !$0.state.isActive }
        let own = if case .running(let addresses) = model.status { addresses.joined(separator: ",") } else { "" }
        return "\(peer.address ?? "") \(ended) \(own)"
    }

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
            if let linkSpeed {
                LabeledContent("Speed on this network", value: linkSpeed)
            }
            if peer.isManual {
                LabeledContent("Added", value: "By address")
            }
            if peer.state != .online {
                // Not while a transfer with it runs or ends: reconnecting closes its channel,
                // which cuts a receive and fails the offers waiting (`AppModel.reconnectBlocker`).
                let blocker = model.reconnectBlocker(peer.id)
                Button("Reconnect", systemImage: "arrow.clockwise") { model.reconnect(peer.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(blocker != nil)
                    .help(blocker.map { "Unavailable while \($0): reconnecting would cut it off" }
                          ?? "Connect to the device again")
            }
        }
        .padding(.vertical, 4)
        // On the stack, which is always there: a task on an empty view never runs. Again after a
        // transfer with the device ends, and when this device's addresses change (another network).
        .task(id: linkSpeedKey) { linkSpeed = await LinkSpeed.text(for: peer) }
    }
}

#if os(macOS)
/// The device page in the main window, for the menu bar's device commands (`WarpCommands`). Set
/// while that window is key, whatever has focus in it; nil when no device page is shown, the
/// window is closed, or another window (Settings) is key.
struct DeviceSelection {
    let peer: ConnectID
    /// Opens the file panel of Send Files….
    let chooseFiles: @MainActor () -> Void
    /// Puts the keyboard focus in the message field.
    let focusMessage: @MainActor () -> Void
}

extension FocusedValues {
    @Entry var deviceSelection: DeviceSelection?
}
#endif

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

/// "Speed on this network": what past transfers with the device on the network it is reached on
/// now say (`LinkHistory`), each way. Nothing without history: nothing is measured on purpose.
enum LinkSpeed {
    /// "to it 42 MB/s · from it 30 MB/s", either part alone, or nil.
    static func text(for peer: PeerSnapshot) async -> String? {
        guard let url = Platform.linkHistoryURL else { return nil }
        let id = peer.id.rawValue
        let address = peer.address
        return await Task.detached(priority: .utility) { () -> String? in
            guard let network = NetworkKey.towards(address) else { return nil }
            let samples = LinkHistory(url: url).samples()
            let toIt = LinkHistory.bytesPerSecond(in: samples, peer: id, network: network, direction: .send)
            let fromIt = LinkHistory.bytesPerSecond(in: samples, peer: id, network: network, direction: .receive)
            let parts = [toIt.map { "to it \(rate($0))" }, fromIt.map { "from it \(rate($0))" }].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }.value
    }

    private static func rate(_ bytesPerSecond: Double) -> String {
        "\(Int64(bytesPerSecond).formatted(.byteCount(style: .file)))/s"
    }
}
