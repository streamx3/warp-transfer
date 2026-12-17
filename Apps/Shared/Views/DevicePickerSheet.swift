// SPDX-License-Identifier: MPL-2.0

#if os(iOS)
import OutboxKit
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers
import WarpCore

/// Where a share from the share sheet goes, when it has no device yet (owner, 2026-12-17): what is
/// being sent, then big rows of devices. One tap on a device that is online sends it: no confirm
/// step. A known device that is not online can be tapped too (owner, 2026-12-17): the share then
/// waits for it and goes when it is found while the app is in front (the app cannot send while it
/// is not); its card says so. One that comes online while the picker is open moves up.
struct DevicePickerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: OutboxCoordinator.PickerRequest
    let outbox: OutboxCoordinator
    /// No device online after `hintDelay`: how to make one appear.
    @State private var lookedLong = false
    /// The share as the picker first showed it: once a device is tapped, the share is on its way
    /// and the coordinator stops describing it, while the sheet is still sliding away.
    @State private var shownItem: OutboxCoordinator.PickerItem?

    private static let hintDelay: Duration = .seconds(8)

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Choose a Device")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
                // Why nothing may be found: no Local Network access, no group code, not running.
                .safeAreaInset(edge: .top, spacing: 0) {
                    StatusBanner()
                }
        }
        // Asks the network again once, as pull to refresh does: devices that left may be back.
        .task { await model.refreshDevices() }
        .task {
            try? await Task.sleep(for: Self.hintDelay)
            lookedLong = true
        }
    }

    @ViewBuilder private var content: some View {
        if let item = outbox.pickerItem(request.id) ?? shownItem {
            let online = onlineDevices
            let others = otherDevices
            List {
                Section {
                    PickerHeader(item: item)
                }
                Section {
                    ForEach(online) { peer in
                        Button { send(to: peer) } label: {
                            // The whole row: a plain button in a list takes taps on its label only.
                            PeerRow(peer: peer, badge: 0)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Sends \(item.title)")
                    }
                    if online.isEmpty {
                        LookingRow()
                    }
                } header: {
                    Text("Send to")
                } footer: {
                    if online.isEmpty, lookedLong {
                        Text("Devices appear here when they are on the same Wi-Fi, have a Warpinator-compatible app open and use the same group code.")
                    }
                }
                if !others.isEmpty {
                    Section {
                        ForEach(others) { entry in
                            Button { wait(for: entry) } label: {
                                RecentDeviceRow(entry: entry)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Sends \(item.title) when it is found")
                        }
                    } header: {
                        Text("Not Online")
                    } footer: {
                        Text("Sent when the device is found while \(Platform.appName) is open.")
                    }
                }
            }
            .animation(.default, value: online.map(\.id))
            .onAppear { if shownItem == nil { shownItem = item } }
        } else {
            // Sent, removed, or taken over meanwhile.
            ContentUnavailableView("Nothing to Send", systemImage: "tray",
                                   description: Text("This share was sent or removed."))
        }
    }

    /// Online, the one used last first, then alphabetical.
    private var onlineDevices: [PeerSnapshot] {
        candidates.filter { outbox.onlinePeers.contains($0.id) }
            .sorted { lhs, rhs in
                let (a, b) = (outbox.lastUsed(lhs.id) ?? .distantPast, outbox.lastUsed(rhs.id) ?? .distantPast)
                return a != b ? a > b : lhs.title.localizedLowercase < rhs.title.localizedLowercase
            }
    }

    /// Known devices that are not online now, from peers.json: after a launch the session knows
    /// only what it has found so far.
    private var otherDevices: [PeerEntry] {
        outbox.recentDevices(excluding: request.excluding)
    }

    private var candidates: [PeerSnapshot] {
        model.sortedPeers.filter { $0.id != request.excluding }
    }

    /// Sends and closes; the device's page, where the share's progress shows, opens once the
    /// sheet is gone (RootView, `OutboxCoordinator.pickedPlace`).
    private func send(to peer: PeerSnapshot) {
        guard outbox.onlinePeers.contains(peer.id) else { return }
        outbox.pick(request.id, target: OutboxCoordinator.target(peer))
        dismiss()
    }

    /// A device that is not online: the share waits for it (`OutboxCoordinator.pick`).
    private func wait(for entry: PeerEntry) {
        outbox.pick(request.id, target: OutboxCoordinator.target(entry))
        dismiss()
    }
}

/// A known device that is not online, with when it was last seen. It leaves this list for the
/// online rows once it is found.
private struct RecentDeviceRow: View {
    let entry: PeerEntry
    @ScaledMetric(relativeTo: .title2) private var symbolWidth: CGFloat = 38

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.symbol ?? "desktopcomputer")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: symbolWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.headline)
                    .lineLimit(1)
                if let machine = entry.machine ?? entry.shownHost, !machine.isEmpty {
                    Text(machine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(seen)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            ProgressView()
                .accessibilityLabel("Looking")
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// "Seen 2 days ago", or "Looking…" when it never was online with us.
    private var seen: String {
        guard let date = entry.lastOnlineAt ?? entry.lastUsedAt else { return "Looking…" }
        return "Seen " + date.formatted(.relative(presentation: .named))
    }
}

/// What is being sent: a thumbnail for photos, videos and PDFs, else the type's icon; then its
/// name or kind and its size, or a message's first line.
private struct PickerHeader: View {
    let item: OutboxCoordinator.PickerItem
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .title) private var side: CGFloat = 64
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 14) {
            preview
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .task(id: item.previewURL) { await loadThumbnail() }
    }

    @ViewBuilder private var preview: some View {
        if let thumbnail {
            Image(uiImage: thumbnail)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                Color.secondary.opacity(0.15)
                Image(systemName: symbol)
                    .font(.title)
                    .foregroundStyle(Color.accentColor)
            }
        }
    }

    private var symbol: String {
        switch item.kind {
        case .message: return "text.bubble"
        case .link: return "link"
        case .folder: return "folder.fill"
        case .media: return "photo.on.rectangle"
        case .file:
            guard let type = item.type else { return "doc.on.doc.fill" }
            if type.conforms(to: .pdf) { return "doc.richtext.fill" }
            if type.conforms(to: .archive) { return "doc.zipper" }
            if type.conforms(to: .audio) { return "waveform" }
            if type.conforms(to: .text) { return "doc.text.fill" }
            return "doc.fill"
        }
    }

    private func loadThumbnail() async {
        guard let url = item.previewURL else { return }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                                   scale: displayScale, representationTypes: .thumbnail)
        // The short side fills the square: `size` alone is a maximum, kept to the aspect ratio.
        request.minimumDimension = side
        thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    }
}

/// While no device is online.
private struct LookingRow: View {
    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Looking for devices…")
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }
}
#endif
