// SPDX-License-Identifier: MPL-2.0

#if os(iOS)
import SwiftUI
import WarpCore

/// "From Share": what the share sheet handed to the app. Every share at the top of the device
/// list, and a device's shares on its page.
struct OutboxSection: View {
    let outbox: OutboxCoordinator
    /// nil on the device list.
    let peer: ConnectID?

    var body: some View {
        let cards = outbox.cards(for: peer)
        let notice = peer == nil ? outbox.interruptedNotice : nil
        if !cards.isEmpty || notice != nil {
            Section {
                ForEach(cards) { card in
                    OutboxCardRow(card: card, outbox: outbox)
                }
            } header: {
                Text("From Share")
            } footer: {
                if let notice {
                    HStack(alignment: .firstTextBaseline) {
                        Text(notice)
                        Spacer(minLength: 8)
                        Button("Dismiss") { outbox.dismissInterruptedNotice() }
                            .buttonStyle(.borderless)
                            .font(.footnote)
                    }
                }
            }
        }
    }
}

private struct OutboxCardRow: View {
    @Environment(AppModel.self) private var model
    let card: OutboxCard
    let outbox: OutboxCoordinator
    @State private var connecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "square.and.arrow.up.circle.fill")
                    .foregroundStyle(.purple)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            status
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }
                VStack(alignment: .leading, spacing: 6) { actions }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    /// "9.6 MB · to thinkbook"
    private var subtitle: String {
        [card.detail, card.device.map { "to \($0)" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var device: String { card.device ?? "the device" }

    @ViewBuilder private var status: some View {
        switch card.status {
        case .chooseDevice:
            Text("Choose a device")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
        case .waitingForDevice:
            Text("Waiting for \(device) to come online")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .waitingForAccept:
            // Leaving the app ends the offer after the grace period.
            Text("Waiting for \(device) to accept · keep \(Platform.appName) open")
                .font(.caption)
                .foregroundStyle(.orange)
        case .sending(let progress):
            Text("Sending…")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let progress {
                ProgressView(value: progress)
            }
        case .notSent(let reason):
            Text("Not sent")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
            if let reason, !reason.isEmpty {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        case .fromShareSheet(let step, let progress):
            Text("Sending from the share sheet")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let step {
                Text(step)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let progress {
                ProgressView(value: progress)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        switch card.status {
        case .fromShareSheet:
            // The sheet owns the share until it ends or the app takes it over.
            EmptyView()
        case .waitingForAccept, .sending:
            if card.activeTransfer != nil {
                Button("Cancel") { outbox.cancel(card.id) }
            }
        case .chooseDevice:
            devicePicker
            removeButton
        case .waitingForDevice, .notSent:
            if card.isOnline, case .notSent = card.status {
                Button("Send now") { outbox.sendNow(card.id) }
                    .buttonStyle(.borderedProminent)
            }
            if !card.isOnline, let address = card.address {
                Button(connecting ? "Connecting…" : "Try last address") { tryAddress(address) }
                    .disabled(connecting)
            }
            devicePicker
            removeButton
        }
    }

    /// Online devices other than the job's own.
    private var devicePicker: some View {
        let others = model.sortedPeers.filter { outbox.onlinePeers.contains($0.id) && $0.id != card.peer }
        return Menu(card.peer == nil ? "Choose a device…" : "Send to another device…") {
            if others.isEmpty {
                Button("No devices online") {}
                    .disabled(true)
            }
            ForEach(others) { peer in
                // The host name too: upstream's title is its user's name, the same on each machine.
                let text = peer.shownHost.map { DeviceNames.sameWords($0, peer.title) ? peer.title : "\(peer.title) · \($0)" }
                    ?? peer.title
                Button { outbox.send(card.id, to: peer) } label: {
                    Label(text, systemImage: peer.symbolName)
                }
            }
        }
        .menuStyle(.button)
    }

    private var removeButton: some View {
        Button("Remove", role: .destructive) { outbox.remove(card.id) }
    }

    /// The device may have moved, or discovery may not reach it.
    private func tryAddress(_ address: String) {
        connecting = true
        Task {
            do {
                try await model.connect(toAddress: address)
            } catch {
                model.report(error, title: "Could Not Connect")
            }
            connecting = false
        }
    }
}
#endif
