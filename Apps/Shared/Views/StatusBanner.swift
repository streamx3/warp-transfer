// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore
#if os(iOS)
import UIKit
#endif

/// Service status, the default-group-code warning and the Local Network hint, stacked above the
/// device list.
struct StatusBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        // Re-evaluated every few seconds: the network hint depends on how long peers have been stuck.
        TimelineView(.periodic(from: .now, by: 5)) { context in
            VStack(spacing: 8) {
                switch model.groupCodeStatus {
                case .loading:
                    Banner(kind: .info, title: "Waiting for the Keychain", message: Self.keychainWaitMessage)
                case .unreadable(let reason):
                    Banner(kind: .error,
                           title: "Group code unavailable",
                           message: "\(reason) The network service stays off rather than use the default code.") {
                        Button("Try Again") { model.restart() }
                    }
                case .ready:
                    if let error = model.groupCodeSaveError {
                        Banner(kind: .error,
                               title: "Group code not saved",
                               message: "\(error) The previous code is still in use.") {
                            Button("Dismiss") { model.dismissGroupCodeSaveError() }
                        }
                    }
                    if model.showsDefaultCodeWarning {
                        Banner(kind: .warning,
                               title: "This network is not protected",
                               message: "You are using the default group code, so anyone on this network can send you files. Auto-accept is disabled. Set your own group code in Settings, on every device.")
                    }
                    if let line = model.sheetWait {
                        // iOS: the share sheet has the ports; the service state says nothing useful.
                        Banner(kind: .info, title: line,
                               message: "\(Platform.appName) goes online as soon as the share sheet lets go of the network.")
                    } else {
                        serviceBanner
                    }
                    if let hint = model.networkHint(at: context.date) {
                        hintBanner(hint)
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    static var keychainWaitMessage: String {
        #if os(macOS)
        "Reading your group code. If macOS asks whether \(Platform.appName) may use it, choose Always Allow. The network service starts once it has been read."
        #else
        "Reading your group code. The network service starts once it has been read."
        #endif
    }

    @ViewBuilder private var serviceBanner: some View {
        switch model.status {
        case .running:
            EmptyView()
        case .starting:
            Banner(kind: .info, title: "Starting…", message: "Opening the network service.")
        case .stopped:
            Banner(kind: .info, title: "Not running", message: "This device is not visible on the network.") {
                Button("Start") { model.restart() }
            }
        case .localNetworkDenied:
            Banner(kind: .error,
                   title: "Local network access is off",
                   message: "This app cannot find or reach other devices until Local Network access is allowed in \(Platform.localNetworkSettingsPath).") {
                #if os(iOS)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                #endif
                Button("Try Again") { model.restart() }
            }
        case .failed(let reason):
            Banner(kind: .error,
                   title: "The network service stopped",
                   message: "\(reason)\n\nIf this keeps happening, check that Local Network access is allowed for this app in \(Platform.localNetworkSettingsPath), and that ports \(model.settings.port) and \(model.settings.authPort) are free.") {
                Button("Try Again") { model.restart() }
            }
        }
    }

    private func hintBanner(_ hint: NetworkHint) -> some View {
        let message = switch hint {
        case .peersUnreachable:
            "Devices were found but none could be reached. Local Network access may be turned off for this app: check \(Platform.localNetworkSettingsPath)."
        case .nothingFound:
            "No devices found yet. Make sure the other device is on the same network and that Local Network access is allowed in \(Platform.localNetworkSettingsPath). You can also add a device by its address."
        }
        return Banner(kind: .info, title: "Can't see the local network?", message: message) {
            #if os(iOS)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            #endif
        }
    }
}

/// One line at the bottom of the device list: how this device appears to others.
struct StatusFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if case .running(let addresses) = model.status {
            VStack(alignment: .leading, spacing: 2) {
                Text("Visible as \(model.settings.displayName)")
                    .font(.caption.weight(.medium))
                if !addresses.isEmpty {
                    Text(addresses.joined(separator: ", "))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}

/// A tinted call-out with an optional row of buttons.
struct Banner<Actions: View>: View {
    enum Kind { case info, warning, error }

    let kind: Kind
    let title: String
    let message: String
    let actions: Actions

    init(kind: Kind, title: String, message: String, @ViewBuilder actions: () -> Actions) {
        self.kind = kind
        self.title = title
        self.message = message
        self.actions = actions()
    }

    private var tint: Color {
        switch kind {
        case .info: .blue
        case .warning: .orange
        case .error: .red
        }
    }

    private var symbol: String {
        switch kind {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.shield.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            actions
                .controlSize(.small)
                .buttonStyle(.bordered)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 8))
        .padding(.horizontal, 8)
    }
}

extension Banner where Actions == EmptyView {
    init(kind: Kind, title: String, message: String) {
        self.init(kind: kind, title: title, message: message) { EmptyView() }
    }
}
