// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore
#if os(macOS)
import AppKit
#else
import QuickLook
#endif

struct TransferRow: View {
    @Environment(AppModel.self) private var model
    let transfer: TransferSnapshot
    #if os(iOS)
    @State private var preview: URL?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: transfer.direction == .incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                    .foregroundStyle(transfer.direction == .incoming ? Color.blue : Color.purple)
                    .accessibilityLabel(transfer.direction == .incoming ? "Incoming" : "Outgoing")
                VStack(alignment: .leading, spacing: 2) {
                    Text(transfer.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(transfer.summaryLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(transfer.stateLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(transfer.stateTint)
            }

            if transfer.topLevelNames.count > 1 {
                Text(namesPreview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            progress
            flags
            actions
        }
        .padding(.vertical, 4)
        #if os(iOS)
        .quickLookPreview($preview, in: transfer.savedItems)
        #endif
    }

    /// The names are the sender's, exactly as they will be written. Bidi overrides and line breaks
    /// in them are shown as escapes, so a name cannot pass for another: "holiday", U+202E,
    /// "gpj.app" would otherwise read as "holidayppa.jpg".
    private var namesPreview: String {
        let shown = transfer.topLevelNames.prefix(4).map(TerminalText.sanitized).joined(separator: ", ")
        return transfer.topLevelNames.count > 4 ? shown + ", …" : shown
    }

    @ViewBuilder private var progress: some View {
        switch transfer.state {
        case .calculating:
            ProgressView()
                .progressViewStyle(.linear)
        case .transferring:
            ProgressView(value: transfer.progress)
            Text(transfer.progressLine)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var flags: some View {
        if transfer.isIncomingOffer {
            if transfer.wouldOverwrite {
                Label(model.settings.overwriteExisting
                      ? "Would overwrite items that already exist"
                      : "Some names already exist; the new items will be renamed",
                      systemImage: "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if transfer.insufficientSpace {
                Label("Not enough free space for this transfer", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        switch transfer.state {
        case .failed(let reason) where !reason.isEmpty:
            Text(reason)
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
        case .finishedWithWarning(let warning):
            Text(warning)
                .font(.caption)
                .foregroundStyle(.orange)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            if transfer.isIncomingOffer {
                Button("Accept") { model.accept(transfer.id) }
                    .buttonStyle(.borderedProminent)
                Button("Decline", role: .destructive) { model.decline(transfer.id) }
            } else if transfer.state == .waitingForPermission {
                Button("Cancel") { model.cancel(transfer.id) }
            } else if transfer.state.isActive {
                Button("Stop") { model.cancel(transfer.id) }
            } else {
                if transfer.direction == .outgoing, transfer.state.canRetry {
                    Button("Retry") { model.retry(transfer.id) }
                }
                if transfer.direction == .incoming, !transfer.savedItems.isEmpty {
                    #if os(macOS)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(transfer.savedItems)
                    }
                    #else
                    Button("Open") { preview = transfer.savedItems.first }
                    #endif
                }
                Button("Remove") { model.remove(transfer.id) }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

struct NoteRow: View {
    let note: NoteItem

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: note.direction == .incoming ? "text.bubble" : "arrow.up.message")
                .foregroundStyle(note.direction == .incoming ? Color.blue : Color.purple)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(note.direction == .incoming ? "Received" : "Sent") \(note.date.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Copy", systemImage: "doc.on.doc") { Platform.copyToPasteboard(note.text) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Copy the message")
        }
        .padding(.vertical, 2)
    }
}

struct NoteComposer: View {
    @Environment(AppModel.self) private var model
    let peer: ConnectID
    let enabled: Bool
    /// Lets the enclosing view react when the user starts typing.
    var focus: FocusState<Bool>.Binding
    @State private var text = ""
    @State private var sending = false

    private var canSend: Bool {
        enabled && !sending && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message", text: $text, prompt: Text(enabled ? "Send a message" : "Available when online"), axis: .vertical)
                .lineLimit(1...5)
                .focused(focus)
                .onSubmit(send)
                .disabled(!enabled)
            Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                .labelStyle(.iconOnly)
                .font(.title2)
                .buttonStyle(.borderless)
                .disabled(!canSend)
        }
        .padding(.vertical, 2)
    }

    private func send() {
        guard canSend else { return }
        let outgoing = text
        sending = true
        Task {
            if await model.sendText(outgoing, to: peer), text == outgoing {
                text = ""
            }
            sending = false
        }
    }
}
