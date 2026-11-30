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
        List(selection: selection) {
            #if os(iOS)
            if let outbox = model.outbox {
                OutboxSection(outbox: outbox, peer: nil)
            }
            #endif
            ForEach(model.sortedPeers) { peer in
                PeerRow(peer: peer, badge: model.attentionCount(for: peer.id))
                    .tag(Optional(peer.id))
                    .contextMenu {
                        Button("Reconnect", systemImage: "arrow.clockwise") { model.reconnect(peer.id) }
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
        }
        .overlay {
            if model.peers.isEmpty, !showsShares {
                ContentUnavailableView {
                    Label("No Devices Yet", systemImage: "network")
                } description: {
                    Text("Computers and phones running a Warpinator-compatible app on this network, with the same group code, appear here.")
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

struct PeerRow: View {
    let peer: PeerSnapshot
    let badge: Int

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.title2)
                .foregroundStyle(peer.state == .online ? Color.accentColor : .secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(addressLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                PeerStateLabel(state: peer.state)
            }
        }
        .padding(.vertical, 2)
        .badge(badge)
    }

    /// "andrii@mint-vm · 192.168.56.2"
    private var addressLine: String {
        [peer.identityLine, peer.address].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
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
