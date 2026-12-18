// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore
#if os(iOS)
import OutboxKit
#endif
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The settings, once the group code has been read. Until then a form would be built from the
/// placeholder code, and closing it would save that over the real one.
struct SettingsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.groupCodeStatus {
        case .ready:
            SettingsForm(settings: model.pendingSettings)
        case .loading:
            ContentUnavailableView {
                Label("Waiting for the Keychain", systemImage: "key")
            } description: {
                Text(StatusBanner.keychainWaitMessage)
            }
        case .unreadable(let reason):
            ContentUnavailableView {
                Label("Group code unavailable", systemImage: "key.slash")
            } description: {
                Text(reason)
            } actions: {
                Button("Try Again") { model.restart() }
            }
        }
    }
}

/// Every user setting. Edits go into a draft; toggles apply at once, text fields on Return, on
/// Apply, or when the form closes. Applying calls `WarpSession.update(configuration:)`.
struct SettingsForm: View {
    @Environment(AppModel.self) private var model
    @State private var draft: AppSettings
    /// What the draft is measured against: `model.pendingSettings` as the form last saw it, plus
    /// whatever this form has applied since. Only differences from it are the user's edits, and
    /// only those are ever applied, as a patch.
    @State private var base: AppSettings
    @State private var portText: String
    @State private var authPortText: String
    @State private var revealCode = false
    /// The network a toggle in Experimental is asking to turn on, while its confirmation shows.
    @State private var confirmingNetwork: OutsideNetwork?

    init(settings: AppSettings) {
        _draft = State(initialValue: settings)
        _base = State(initialValue: settings)
        _portText = State(initialValue: String(settings.port))
        _authPortText = State(initialValue: String(settings.authPort))
    }

    var body: some View {
        Form {
            groupCodeSection
            deviceSection
            receivingSection
            deviceListSection
            networkSection
            #if os(iOS)
            shareSheetSection
            #endif
            experimentalSection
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
        // Changes from elsewhere (another settings window) or a save that failed show up in the
        // fields the user has not touched; fields being edited keep the user's value.
        .onChange(of: model.pendingSettings) { _, latest in
            rebase(onto: latest)
        }
        .onDisappear(perform: commit)
    }

    // MARK: Sections

    private var groupCodeSection: some View {
        Section {
            // Keyed on the applied settings, not the draft: removing this row mid-typing would
            // re-lay out the form and take focus away from the field below.
            if model.pendingSettings.usesDefaultGroupCode {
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
            if let error = model.groupCodeSaveError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Group Code")
        } footer: {
            Text("Devices connect only when they share the same code. It is case-sensitive and stored in the Keychain.")
        }
    }

    private var deviceSection: some View {
        Section {
            labeledField("Display name", text: $draft.displayName)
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
            Toggle("Accept transfers from all devices automatically", isOn: autoAcceptBinding)
                .disabled(autoAcceptBlocked)
            Toggle("Replace files with the same name", isOn: toggleBinding(\.overwriteExisting))
        } header: {
            Text("Receiving")
        } footer: {
            if draft.usesDefaultGroupCode {
                Text("Auto-accept stays off while the default group code is in use.")
            } else if base.usesDefaultGroupCode {
                Text("Save the new group code (press Return) before turning on auto-accept.")
            } else {
                Text("When replacing is off, an incoming item whose name is taken is saved under a new name.")
            }
        }
    }

    private var deviceListSection: some View {
        Section {
            Toggle("Show offline devices", isOn: toggleBinding(\.showOfflineDevices))
        } header: {
            Text("Device List")
        } footer: {
            Text("When this is off, devices that left the network are hidden unless there is something new on their page.")
        }
    }

    #if os(iOS)
    /// Read by the share sheet when the user leaves it before a share is sent; off by default.
    @AppStorage(SheetSettings.finishInAppKey, store: SheetSettings.defaults) private var finishInApp = false

    private var shareSheetSection: some View {
        Section {
            Toggle("Finish in Warp Transfer", isOn: $finishInApp)
        } header: {
            Text("Share Sheet")
        } footer: {
            Text("If you leave the share sheet before a share is sent, Warp Transfer sends it the next time you open it.")
        }
    }
    #endif

    private var networkSection: some View {
        Section {
            Toggle("Use compression", isOn: toggleBinding(\.preferCompression))
            labeledField("Transfer port", text: $portText)
                .onSubmit(commit)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            labeledField("Registration port", text: $authPortText)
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

    /// A network outside the local one that the user may allow (Settings ▸ Experimental).
    enum OutsideNetwork: Identifiable {
        case vpn, carrier
        var id: Self { self }
        var key: WritableKeyPath<AppSettings, Bool> { self == .vpn ? \.allowsVPN : \.allowsCarrier }
        var name: String { self == .vpn ? "a VPN" : "a carrier network" }
    }

    private var experimentalSection: some View {
        Section {
            Toggle("Allow sharing over VPN", isOn: outsideNetworkBinding(.vpn))
                .disabled(outsideNetworksBlocked)
            #if os(iOS)
            Toggle("Allow sharing over carrier network", isOn: outsideNetworkBinding(.carrier))
                .disabled(outsideNetworksBlocked)
            #endif
        } header: {
            Text("Experimental")
        } footer: {
            if outsideNetworksBlocked {
                Text("Set your own group code first: with the default one, this device stays on the local network, as anyone could know the code.")
            } else {
                Text("Off: this device listens, announces itself and connects only on Wi-Fi and other local networks.")
            }
        }
        .alert("Make this device visible outside your local network?",
               isPresented: Binding(get: { confirmingNetwork != nil }, set: { if !$0 { confirmingNetwork = nil } }),
               presenting: confirmingNetwork) { network in
            Button("Cancel", role: .cancel) { confirmingNetwork = nil }
                .keyboardShortcut(.defaultAction)
            Button("I Accept the Risk", role: .destructive) {
                confirmingNetwork = nil
                toggleBinding(network.key).wrappedValue = true
            }
        } message: { network in
            Text("On \(network.name), this device answers anyone who can reach it. Answering at all reveals that it is there, and whoever finds it may attack it: the group code cannot hide it. Turn this on only if you accept that risk entirely. Warp Transfer and its authors are not responsible for anything that follows.")
        }
    }

    /// Like auto-accept: needs a real group code, both typed and saved.
    private var outsideNetworksBlocked: Bool { draft.usesDefaultGroupCode || base.usesDefaultGroupCode }

    /// Shown off while blocked. Turning it on asks first (`confirmingNetwork`); off goes at once.
    private func outsideNetworkBinding(_ network: OutsideNetwork) -> Binding<Bool> {
        let stored = toggleBinding(network.key)
        return Binding(get: { stored.wrappedValue && !outsideNetworksBlocked },
                       set: { on in
                           if on { confirmingNetwork = network } else { stored.wrappedValue = false }
                       })
    }

    /// A text field with a visible title. iOS forms show a `TextField`'s title only as its
    /// placeholder, so a filled-in field would otherwise have no label at all.
    @ViewBuilder
    private func labeledField(_ title: String, text: Binding<String>) -> some View {
        #if os(iOS)
        LabeledContent(title) {
            TextField(title, text: text)
                .multilineTextAlignment(.trailing)
        }
        #else
        TextField(title, text: text)
        #endif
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
        candidate.map { $0 != base }
            ?? true
    }

    /// Applies the fields the user changed in this form (not the whole draft).
    private func commit() {
        guard let candidate, candidate != base else { return }
        let previous = base
        base = candidate
        // Show what is being saved: canonical port numbers, no auto-accept with the default code.
        draft.autoAccept = candidate.autoAccept
        portText = String(candidate.port)
        authPortText = String(candidate.authPort)
        // The group code goes in a change of its own, after the rest: it may wait on a Keychain
        // dialog, and if that is denied the other fields should still be saved.
        var rest = candidate
        rest.groupCode = previous.groupCode
        // Turning auto-accept off for the default code belongs to the code change: if that is
        // denied, auto-accept stays as it was. (`merging` turns it off when the code lands.)
        if candidate.usesDefaultGroupCode { rest.autoAccept = previous.autoAccept }
        if rest != previous { model.apply(rest, since: previous) }
        if candidate.groupCode != previous.groupCode { model.apply(candidate, since: rest) }
    }

    /// A toggle saves at once and only itself: never other fields that are mid-edit, and never
    /// because the form updated it (only a user's change goes through this setter).
    private func toggleBinding(_ key: WritableKeyPath<AppSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { draft[keyPath: key] },
            set: { value in
                draft[keyPath: key] = value
                let previous = base
                var edited = base
                edited[keyPath: key] = value
                base[keyPath: key] = value
                model.apply(edited, since: previous)
            })
    }

    /// Auto-accept needs a real group code, both typed and saved: the toggle saves against the
    /// saved settings, and with the default code there it would be stored as off whatever it shows.
    private var autoAcceptBlocked: Bool { draft.usesDefaultGroupCode || base.usesDefaultGroupCode }

    /// Shown off while it cannot be on, whatever is stored.
    private var autoAcceptBinding: Binding<Bool> {
        let stored = toggleBinding(\.autoAccept)
        return Binding(get: { stored.wrappedValue && !autoAcceptBlocked },
                       set: { stored.wrappedValue = $0 })
    }

    private func revert() {
        model.dismissGroupCodeSaveError()
        draft = model.pendingSettings
        base = model.pendingSettings
        portText = String(model.pendingSettings.port)
        authPortText = String(model.pendingSettings.authPort)
    }

    /// Takes `latest` into every field whose draft value is still the one it started from.
    private func rebase(onto latest: AppSettings) {
        var next = draft
        if draft.groupCode == base.groupCode { next.groupCode = latest.groupCode }
        if draft.displayName == base.displayName { next.displayName = latest.displayName }
        if draft.autoAccept == base.autoAccept { next.autoAccept = latest.autoAccept }
        if draft.overwriteExisting == base.overwriteExisting { next.overwriteExisting = latest.overwriteExisting }
        if draft.preferCompression == base.preferCompression { next.preferCompression = latest.preferCompression }
        if draft.showOfflineDevices == base.showOfflineDevices { next.showOfflineDevices = latest.showOfflineDevices }
        if portText == String(base.port) { portText = String(latest.port) }
        if authPortText == String(base.authPort) { authPortText = String(latest.authPort) }
        draft = next
        base = latest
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
                    AppIconImage(size: 64)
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
        #if os(iOS)
        // macOS: the Settings window's tab names the window; a title of its own fights the tab bar.
        .navigationTitle("About")
        #endif
    }
}

/// The session's diagnostic lines (`WarpEvent.log`), newest last.
struct LogView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        #if os(macOS)
        // In the Settings window the tabs are the toolbar: an item of the Log tab's own there
        // (and a title of its own) put the tab bar's selection out of step with the pane shown.
        VStack(spacing: 0) {
            HStack {
                Spacer()
                copyButton
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            Divider()
            lines
        }
        #else
        lines
            .toolbar { copyButton }
            .navigationTitle("Log")
        #endif
    }

    private var lines: some View {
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
    }

    private var copyButton: some View {
        Button("Copy Log", systemImage: "doc.on.doc") {
            Platform.copyToPasteboard(model.logLines.joined(separator: "\n"))
        }
        .disabled(model.logLines.isEmpty)
    }
}

/// The app's own icon as the system shows it, for About (owner, 2026-12-18: not the placeholder
/// symbol from before the icon existed). Read from the bundle, so it is always the current one.
private struct AppIconImage: View {
    let size: CGFloat

    var body: some View {
        Group {
            #if os(macOS)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: size, height: size)
            #else
            if let icon = Self.icon {
                Image(uiImage: icon)
                    .resizable()
                    .frame(width: size, height: size)
                    // The system's app icon shape: the image in the bundle is square.
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: size * 0.8))
                    .foregroundStyle(.tint)
            }
            #endif
        }
        .accessibilityHidden(true)
    }

    #if os(iOS)
    /// The icon's artwork. Never `UIImage(named: "AppIcon")`: the icon is an Icon Composer document,
    /// and UIKit asserts (crashes) turning its layered rendition into an image. The artwork layer is a
    /// plain image in the same catalog (`<icon>_Assets/<layer file>`, Icon/AppIcon.icon); if that name
    /// ever changes, the flattened icon file Xcode puts in the bundle for older systems.
    private static let icon: UIImage? = {
        if let art = UIImage(named: "AppIcon_Assets/warp-burst") { return art }
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        for name in (primary?["CFBundleIconFiles"] as? [String] ?? []).reversed() {
            for suffix in ["@3x", "@2x", "@2x~ipad"] {
                if let path = Bundle.main.path(forResource: name + suffix, ofType: "png"),
                   let image = UIImage(contentsOfFile: path) { return image }
            }
        }
        return nil
    }()
    #endif
}

