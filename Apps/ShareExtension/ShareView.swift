// SPDX-License-Identifier: MPL-2.0

import OutboxKit
import SwiftUI

/// The sheet: what is being sent, the devices from the app's last snapshot, then a short end
/// screen. A navigation bar with Cancel and Send, and no modal over the sheet (HIG, share
/// extensions).
struct ShareView: View {
    @Bindable var model: ShareModel

    var body: some View {
        NavigationStack {
            content
                .safeAreaInset(edge: .bottom) { appButton }
                .navigationTitle(ShareModel.appName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .preparing:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .choosing, .committing:
            ChooserForm(model: model)
        case .sending(let device), .connecting(let device):
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text("Sending to \(device)…")
                    .font(.headline)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .awaitingAccept(let device, let since):
            WaitingCard(device: device, since: since)
        case .retrying(_, let message):
            // The sheet tries again by itself; Cancel drops the share.
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("Keep this open until it's sent.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .notSent(_, let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Button(model.isTextShare ? "Send Again" : "Try Again") { model.tryAgain() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .pulling(let device, let bytes, let total, let rate, let finishing):
            PullCard(device: device, bytes: bytes, total: total, bytesPerSecond: rate, finishing: finishing,
                     stopping: model.stoppingFiles)
        case .settling:
            // A moment: the share is being saved for the app, or tidied up. No actions.
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text("Finishing up…")
                    .font(.headline)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .handedOff(let ending):
            let app = ShareModel.appName
            switch ending {
            case .claimed:
                EndScreen(symbol: "arrow.up.circle.fill", tint: .accentColor, message: "Sending from \(app)")
            case .sent(let device):
                EndScreen(symbol: "checkmark.circle.fill", tint: .green, message: "Sent to \(device)")
            case .waitingInApp(let device):
                EndScreen(symbol: "tray.full.fill", tint: .accentColor,
                          message: device == nil ? "Choose a device in \(app)" : "Waiting in \(app)")
            case .notified(let device):
                EndScreen(symbol: "bell.badge.fill", tint: .accentColor,
                          message: device == nil
                              ? "Saved. Tap the notification to choose a device."
                              : "Saved. Tap the notification to send.")
            case .queued(let device):
                EndScreen(symbol: "tray.full.fill", tint: .accentColor,
                          message: device.map { "Saved for \($0). Open \(app) to send." }
                              ?? "Saved. Open \(app) to choose a device.")
            case .unconfirmed(let device):
                EndScreen(symbol: "exclamationmark.circle.fill", tint: .orange,
                          message: "Not confirmed by \(device). Saved in \(app).")
            case .declined(let device):
                EndScreen(symbol: "xmark.circle.fill", tint: .orange, message: "\(device) declined.")
            case .notAccepted(let device):
                EndScreen(symbol: "tray.full.fill", tint: .accentColor,
                          message: "\(device) hasn't accepted yet. Saved in \(app).")
            case .continuedInApp(let device):
                EndScreen(symbol: "bell.badge.fill", tint: .accentColor,
                          message: "Tap the notification to keep going. \(app) keeps the screen on while \(device) decides.")
            case .notCompleted(let device):
                EndScreen(symbol: "exclamationmark.circle.fill", tint: .orange,
                          message: "Not sent completely to \(device). Saved in \(app).")
            case .stopped:
                EndScreen(symbol: "stop.circle.fill", tint: .orange, message: "Stopped. Saved in \(app).")
            case .dropped(let device):
                EndScreen(symbol: "xmark.circle.fill", tint: .orange,
                          message: "Not sent to \(device). The share sheet closed before it finished.")
            }
        case .failed(let message):
            EndScreen(symbol: "exclamationmark.triangle.fill", tint: .orange, message: message)
        }
    }

    /// "Send from Warp Transfer": only offered (`ShareModel.offersApp`), never automatic.
    @ViewBuilder
    private var appButton: some View {
        if model.offersApp {
            Button("Send from \(ShareModel.appName)") { model.sendFromApp() }
                .buttonStyle(.bordered)
                .padding(.bottom, 12)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if model.canCancel {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { model.cancel() }
            }
        } else if model.canCancelSending {
            // Before the pull: the share is dropped.
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { model.cancelSending() }
            }
        } else if case .pulling = model.phase {
            // During the pull: cut, and saved for a tap.
            ToolbarItem(placement: .cancellationAction) {
                Button("Stop", role: .destructive) { model.stopSending() }
                    .disabled(model.stoppingFiles)
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            switch model.phase {
            case .preparing, .choosing:
                Button("Send") { model.send() }
                    .disabled(!model.canSend)
            case .committing, .sending, .connecting, .settling, .retrying:
                ProgressView()
            case .awaitingAccept, .pulling:
                EmptyView()
            case .handedOff, .failed, .notSent:
                Button("Done") { model.done() }
            }
        }
    }
}

/// Files from the sheet: the device asks. It may take a while, so the time waited shows after
/// 5 s. The sheet keeps the share until it is sent: no hand-off to the app from here.
private struct WaitingCard: View {
    let device: String
    let since: Date

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "hourglass")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Waiting for \(device) to accept")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("Accept on \(device) to start.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            TimelineView(.periodic(from: since, by: 1)) { context in
                let waited = Int(context.date.timeIntervalSince(since))
                Text(waited >= 5 ? Duration.seconds(waited).formatted(.time(pattern: .minuteSecond)) : " ")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(waited >= 5 ? "Waiting for \(waited) seconds" : "")
                    // Blank for the first 5 s: not a stop for VoiceOver.
                    .accessibilityHidden(waited < 5)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Files from the sheet: the device pulls. "Sending to thinkbook · 84 MB of 190 MB · 7 s left";
/// "Finishing…" once every piece is out.
private struct PullCard: View {
    let device: String
    let bytes: UInt64
    let total: UInt64
    let bytesPerSecond: Double
    let finishing: Bool
    let stopping: Bool

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.up.circle")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Sending to \(device)")
                .font(.headline)
                .multilineTextAlignment(.center)
            ProgressView(value: fraction)
            Text(detail)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fraction: Double {
        guard total > 0 else { return finishing ? 1 : 0 }
        return min(1, Double(bytes) / Double(total))
    }

    private var detail: String {
        if stopping { return "Stopping…" }
        if finishing || (total > 0 && bytes >= total) { return "Finishing…" }
        let sizes = "\(ShareModel.byteText(bytes)) of \(ShareModel.byteText(total))"
        guard bytesPerSecond > 1, total > bytes else { return sizes }
        let seconds = Int((Double(total - bytes) / bytesPerSecond).rounded(.up))
        let left = seconds < 60 ? "\(seconds) s left" : "\((seconds + 59) / 60) min left"
        return "\(sizes) · \(left)"
    }
}

/// What is being sent, and where to.
private struct ChooserForm: View {
    @Bindable var model: ShareModel

    var body: some View {
        Form {
            if model.isTextShare {
                messageSection
            } else {
                Section {
                    ItemsHeader(model: model)
                }
            }
            Section {
                ForEach(model.peers) { peer in
                    PeerChoiceRow(peer: peer, status: model.status(of: peer),
                                  isSelected: model.destination == .device(peer.id)) {
                        model.destination = .device(peer.id)
                    }
                }
                ChoiceRow(symbol: "rectangle.stack", title: "Choose in \(ShareModel.appName)", detail: nil,
                          isSelected: model.destination == .app) {
                    model.destination = .app
                }
            } header: {
                Text("Send to")
            } footer: {
                footer
            }
        }
        .disabled(model.phase == .committing)
    }

    private var messageSection: some View {
        Section {
            if model.stagingDone {
                TextEditor(text: $model.text)
                    .frame(minHeight: 120)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        } header: {
            Text(model.isLink ? "Link" : "Message")
        } footer: {
            if let status = model.statusLine, model.phase == .committing {
                Text(status)
            } else if model.textGoesAsFile {
                Text("This goes as a file, \(SharedText.fileName), which the device has to accept.")
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        let lines = [
            model.peers.isEmpty ? "Open \(ShareModel.appName) once so it can find your devices." : nil,
            model.isOverDirectLimit ? "Keep this open until it's sent." : nil,
            model.pendingLine,
        ].compactMap { $0 }
        if !lines.isEmpty {
            Text(lines.joined(separator: "\n\n"))
        }
    }
}

/// "3 photos · 9.6 MB" with thumbnails, and the staging progress.
private struct ItemsHeader: View {
    let model: ShareModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.thumbnails.isEmpty {
                Image(systemName: symbol)
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                HStack(spacing: 6) {
                    ForEach(model.thumbnails) { thumbnail in
                        Image(decorative: thumbnail.image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            Text(model.estimateText.map { "\(model.title) · \($0)" } ?? model.title)
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
            if let skipped = model.skippedLine {
                Text(skipped)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let status = model.statusLine {
                ProgressView(value: model.stagingDone ? 1 : model.fraction) {
                    Text(status)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var symbol: String {
        let kinds = model.plannedKinds
        if kinds.allSatisfy({ $0 == .image }) { return "photo.on.rectangle" }
        if kinds.allSatisfy({ $0 == .movie }) { return "video" }
        return kinds.count == 1 ? "doc" : "doc.on.doc"
    }
}

private struct PeerChoiceRow: View {
    let peer: PeerEntry
    let status: (text: String, isOnline: Bool)
    let isSelected: Bool
    let choose: () -> Void

    var body: some View {
        let usable = peer.lastState != .wrongGroupCode
        // The title is what the device calls itself; the second line says which machine it is and
        // what kind. A device on another group code keeps its symbol, dimmed, and says so.
        ChoiceRow(symbol: peer.symbol ?? "desktopcomputer", title: peer.title,
                  machine: ShareModel.machine(of: peer), detail: status.text,
                  detailTint: status.isOnline ? .green : .secondary, isSelected: isSelected, choose: choose)
            .disabled(!usable)
    }
}

private struct ChoiceRow: View {
    let symbol: String
    let title: String
    /// Shown before the detail, in the secondary colour.
    var machine: String? = nil
    let detail: String?
    var detailTint: Color = .secondary
    let isSelected: Bool
    let choose: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    /// Room for the widest symbol, macbook, about 1.7 times the font's size, at every text size.
    @ScaledMetric(relativeTo: .title3) private var symbolWidth: CGFloat = 35

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(isEnabled ? Color.accentColor : .secondary)
                    .frame(width: symbolWidth)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(isEnabled ? .primary : .secondary)
                        .lineLimit(1)
                    if machine != nil || detail != nil {
                        HStack(spacing: 0) {
                            // When the line is too long, the machine gives way in its middle, so
                            // the host's start and the type stay.
                            if let machine {
                                Text(machine)
                                    .foregroundStyle(.secondary)
                                    .truncationMode(.middle)
                            }
                            // The status keeps its room, and the separator stays with it.
                            if let detail {
                                HStack(spacing: 0) {
                                    if machine != nil {
                                        Text(verbatim: " · ")
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(detail)
                                        .foregroundStyle(detailTint)
                                }
                                .layoutPriority(1)
                            }
                        }
                        .font(.caption)
                        .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The last screen: a symbol and one sentence.
private struct EndScreen: View {
    let symbol: String
    let tint: Color
    let message: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 48))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
