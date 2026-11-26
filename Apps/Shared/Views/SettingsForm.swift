// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Every user setting. Edits go into a draft; toggles apply at once, text fields on Return, on
/// Apply, or when the form closes. Applying calls `WarpSession.update(configuration:)`.
struct SettingsForm: View {
    @Environment(AppModel.self) private var model
    @State private var draft: AppSettings
    @State private var portText: String
    @State private var authPortText: String
    @State private var revealCode = false

    init(settings: AppSettings) {
        _draft = State(initialValue: settings)
        _portText = State(initialValue: String(settings.port))
        _authPortText = State(initialValue: String(settings.authPort))
    }

    var body: some View {
        Form {
            groupCodeSection
            deviceSection
            receivingSection
            networkSection
            if hasChanges {
                Section {
                    HStack {
                        if let problem = validationProblem {
                            Label(problem, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .font(.callout)
                        }
                        Spacer()
                        Button("Revert", action: revert)
                        Button("Apply", action: commit)
                            .buttonStyle(.borderedProminent)
                            .disabled(validationProblem != nil)
                    }
                }
            }
            #if os(iOS)
            Section {
                NavigationLink("About") { AboutView() }
                NavigationLink("Log") { LogView() }
            }
            #endif
        }
        .formStyle(.grouped)
        .onChange(of: [draft.autoAccept, draft.overwriteExisting, draft.preferCompression]) {
            commit()
        }
        .onDisappear(perform: commit)
    }

    // MARK: Sections

    private var groupCodeSection: some View {
        Section {
            // Keyed on the applied settings, not the draft: removing this row mid-typing would
            // re-lay out the form and take focus away from the field below.
            if model.settings.usesDefaultGroupCode {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("This network is not protected")
                            .font(.headline)
                        Text("“\(GroupKey.insecureDefaultCode)” is the default group code: anyone on this network can send you files, and auto-accept is disabled. Choose a code of your own and enter it on every device you use.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.shield.fill")
                        .foregroundStyle(.orange)
                        .font(.title2)
                }
            }
            HStack {
                Group {
                    if revealCode {
                        TextField("Group code", text: $draft.groupCode)
                    } else {
                        SecureField("Group code", text: $draft.groupCode)
                    }
                }
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit(commit)
                Button(revealCode ? "Hide" : "Show", systemImage: revealCode ? "eye.slash" : "eye") {
                    revealCode.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(revealCode ? "Hide the code" : "Show the code")
            }
        } header: {
            Text("Group Code")
        } footer: {
            Text("Devices connect only when they share the same code. It is case-sensitive and stored in the Keychain.")
        }
    }

    private var deviceSection: some View {
        Section {
            TextField("Display name", text: $draft.displayName)
                .onSubmit(commit)
            LabeledContent("Host name", value: model.hostname)
        } header: {
            Text("This Device")
        } footer: {
            Text("Other devices show the display name.")
        }
    }

    private var receivingSection: some View {
        Section {
            LabeledContent("Save to") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(folderName)
                    #if os(macOS)
                    Text(model.downloadDirectory.path(percentEncoded: false))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    #endif
                }
            }
            #if os(macOS)
            HStack {
                Spacer()
                if !model.isDefaultDownloadDirectory {
                    Button("Use Downloads") { model.resetDownloadDirectory() }
                }
                Button("Show in Finder") { NSWorkspace.shared.open(model.downloadDirectory) }
                Button("Change…", action: chooseFolder)
            }
            #endif
            Toggle("Accept transfers automatically", isOn: $draft.autoAccept)
                .disabled(draft.usesDefaultGroupCode)
            Toggle("Replace files with the same name", isOn: $draft.overwriteExisting)
        } header: {
            Text("Receiving")
        } footer: {
            if draft.usesDefaultGroupCode {
                Text("Auto-accept stays off while the default group code is in use.")
            } else {
                Text("When replacing is off, an incoming item whose name is taken is saved under a new name.")
            }
        }
    }

    private var networkSection: some View {
        Section {
            Toggle("Use compression", isOn: $draft.preferCompression)
            TextField("Transfer port", text: $portText)
                .onSubmit(commit)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            TextField("Registration port", text: $authPortText)
                .onSubmit(commit)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            if portText != String(AppSettings.defaultPort) || authPortText != String(AppSettings.defaultAuthPort) {
                Button("Use Default Ports") {
                    portText = String(AppSettings.defaultPort)
                    authPortText = String(AppSettings.defaultAuthPort)
                    commit()
                }
            }
        } header: {
            Text("Network")
        } footer: {
            Text("Compression is used only when both devices want it. Other devices expect ports \(String(AppSettings.defaultPort)) and \(String(AppSettings.defaultAuthPort)) unless they were changed there too.")
        }
    }

    // MARK: Draft handling

    private var folderName: String {
        #if os(macOS)
        FileManager.default.displayName(atPath: model.downloadDirectory.path(percentEncoded: false))
        #else
        "On My \(UIDevice.current.model) › \(Platform.appName)"
        #endif
    }

    private var validationProblem: String? {
        if draft.groupCode.isEmpty { return "The group code can't be empty." }
        guard let port = UInt16(portText), let authPort = UInt16(authPortText),
              port >= 1024, authPort >= 1024
        else { return "Ports must be numbers from 1024 to 65535." }
        if port == authPort { return "The two ports must differ." }
        return nil
    }

    /// The draft with the port fields folded in, or nil when something is invalid.
    private var candidate: AppSettings? {
        guard validationProblem == nil, let port = UInt16(portText), let authPort = UInt16(authPortText) else {
            return nil
        }
        var settings = draft
        settings.port = port
        settings.authPort = authPort
        if settings.usesDefaultGroupCode { settings.autoAccept = false }
        return settings
    }

    private var hasChanges: Bool {
        candidate.map { $0 != model.settings }
            ?? true
    }

    private func commit() {
        guard let candidate else { return }
        model.apply(candidate)
    }

    private func revert() {
        draft = model.settings
        portText = String(model.settings.port)
        authPortText = String(model.settings.authPort)
    }

    #if os(macOS)
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.downloadDirectory
        panel.prompt = "Choose"
        panel.message = "Choose where received files are saved."
        if panel.runModal() == .OK, let url = panel.url {
            model.setDownloadDirectory(url)
        }
    }
    #endif
}

struct AboutView: View {
    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.left.arrow.right.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(.tint)
                    Text(Platform.appName)
                        .font(.title2.weight(.semibold))
                    Text("Version \(Platform.version)")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            Section {
                Text("Third-party, Warpinator-compatible. Not affiliated with Linux Mint or the Warpinator developers.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("The name Warpinator is used only to say which network protocol this app speaks.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("License") {
                LabeledContent("License", value: "MPL-2.0")
                Text("This app is free software under the Mozilla Public License, version 2.0.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = URL(string: "https://mozilla.org/MPL/2.0/") {
                    Link("Read the license", destination: url)
                }
            }
            Section("Open-Source Components") {
                LabeledContent("gRPC Swift", value: "Apache-2.0")
                LabeledContent("SwiftNIO, NIO SSL", value: "Apache-2.0")
                LabeledContent("Swift Protobuf", value: "Apache-2.0")
                LabeledContent("Swift Crypto, Swift Certificates, Swift ASN.1", value: "Apache-2.0")
                LabeledContent("swift-sodium, libsodium", value: "ISC")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("About")
    }
}

/// The session's diagnostic lines (`WarpEvent.log`), newest last.
struct LogView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            Text(model.logLines.joined(separator: "\n"))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .overlay {
            if model.logLines.isEmpty {
                ContentUnavailableView("Nothing Logged Yet", systemImage: "text.alignleft")
            }
        }
        .toolbar {
            Button("Copy Log", systemImage: "doc.on.doc") {
                Platform.copyToPasteboard(model.logLines.joined(separator: "\n"))
            }
            .disabled(model.logLines.isEmpty)
        }
        .navigationTitle("Log")
    }
}
