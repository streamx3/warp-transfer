// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore

struct PeerList: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @State private var dropTarget: ConnectID?
    #endif

    var body: some View {
        let selection = Binding(get: { model.selectedPeer }, set: { model.select($0) })
        let peers = model.visiblePeers
        let hidden = model.peers.count - peers.count
        let showsEmptyState = peers.isEmpty && !showsShares
        List(selection: selection) {
            #if os(iOS)
            if let outbox = model.outbox {
                OutboxSection(outbox: outbox, peer: nil)
            }
            #endif
            ForEach(peers) { peer in
                PeerRow(peer: peer, badge: model.attentionCount(for: peer.id))
                    .tag(Optional(peer.id))
                    .contextMenu {
                        // Each only for a device that is not online and has nothing running, as
                        // on the device page and in the menu bar (`DeviceActions`): either closes
                        // its channel, which cuts a receive and fails the offers waiting.
                        if model.reconnectBlocker(peer.id) == nil {
                            Button("Reconnect", systemImage: "arrow.clockwise") { model.reconnect(peer.id) }
                        }
                        if model.canForget(peer.id) {
                            Button("Forget Device…", systemImage: "trash", role: .destructive) {
                                model.requestForget(peer.id)
                            }
                        }
                    }
                    #if os(macOS)
                    .dropDestination(for: URL.self) { urls, _ in
                        guard peer.state == .online, !urls.isEmpty else { return false }
                        model.send(urls, to: peer.id)
                        return true
                    } isTargeted: { targeted in
                        if targeted { dropTarget = peer.id } else if dropTarget == peer.id { dropTarget = nil }
                    }
                    .listRowBackground(dropTarget == peer.id ? Color.accentColor.opacity(0.25) : nil)
                    #endif
            }
            // Where the others went, and the way back to their history. The empty state says it
            // when nothing else is listed (on iOS, share cards keep the empty state away).
            if hidden > 0, !showsEmptyState {
                HiddenDevicesRow(count: hidden) { model.setShowsOfflineDevices(true) }
            }
        }
        #if os(iOS)
        // Asks the session only: the share cards above the devices are not touched.
        .refreshable { await model.refreshDevices() }
        #endif
        .overlay {
            if showsEmptyState {
                if hidden == 0 {
                    ContentUnavailableView {
                        Label("No Devices Yet", systemImage: "network")
                    } description: {
                        Text("Computers and phones running a Warpinator-compatible app on this network, with the same group code, appear here.")
                    }
                    // Nothing to tap here: a pull to refresh that starts on it reaches the list.
                    .allowsHitTesting(false)
                } else {
                    // Every known device left the network, and the setting hides them all.
                    ContentUnavailableView {
                        Label("No Devices Online", systemImage: "moon.zzz")
                    } description: {
                        Text(HiddenDevicesRow.message(hidden))
                    } actions: {
                        Button("Show Offline Devices") { model.setShowsOfflineDevices(true) }
                    }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            StatusBanner()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StatusFooter()
        }
    }

    /// iOS: shares from the share sheet are listed even before any device is found, and the
    /// empty-list message would cover them.
    private var showsShares: Bool {
        #if os(iOS)
        model.outbox?.hasCards ?? false
        #else
        false
        #endif
    }
}

/// The last line of the device list while devices that left the network are hidden.
private struct HiddenDevicesRow: View {
    let count: Int
    let show: () -> Void

    static func message(_ count: Int) -> String {
        count == 1 ? "1 device that left the network is hidden." : "\(count) devices that left the network are hidden."
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Self.message(count))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Show", action: show)
                .buttonStyle(.borderless)
        }
        .font(.footnote)
    }
}

struct PeerRow: View {
    let peer: PeerSnapshot
    let badge: Int

    /// Room for the widest symbol, macbook, about 1.7 times the font's size, at every text size.
    /// The title2 font is 22 pt on iOS and 17 pt on macOS.
    #if os(macOS)
    @ScaledMetric(relativeTo: .title2) private var symbolWidth: CGFloat = 30
    #else
    @ScaledMetric(relativeTo: .title2) private var symbolWidth: CGFloat = 38
    #endif

    var body: some View {
        // The device's own name, then which machine it is ("thinkbook · Linux"). The address is on
        // the device page.
        let machine = peer.machineLine
        HStack(spacing: 10) {
            // Hidden from VoiceOver like the share sheet's: the system's own description of a
            // symbol can be wrong for the device ("PC desktop computer" for a laptop), and the
            // machine line says the type in words.
            Image(systemName: peer.symbolName)
                .font(.title2)
                .foregroundStyle(peer.state == .online ? Color.accentColor : .secondary)
                .frame(width: symbolWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.title)
                    .font(.headline)
                    .lineLimit(1)
                if !machine.isEmpty {
                    Text(machine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                PeerStateLabel(state: peer.state)
            }
        }
        .padding(.vertical, 2)
        .badge(badge)
    }
}

struct PeerStateLabel: View {
    let state: PeerState

    var body: some View {
        Label(state.label, systemImage: state.symbol)
            .font(.caption)
            .foregroundStyle(state.tint)
            .help(state.detail ?? state.label)
    }
}
