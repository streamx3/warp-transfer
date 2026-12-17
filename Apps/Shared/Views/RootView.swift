// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore

/// Device list on the left (or as the root on iPhone), the selected device on the right.
struct RootView: View {
    @Environment(AppModel.self) private var model
    #if os(iOS)
    @State private var showingSettings = false
    #endif

    var body: some View {
        NavigationSplitView {
            PeerList()
                .navigationTitle("Devices")
                #if os(macOS)
                // Capped: a sidebar dragged wider takes its width from the detail column when the
                // window shrinks, and at the minimum width (680 pt) the device page's toolbar
                // needs about 300 pt of it (PeerDetail). 300 leaves it 380.
                .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 300)
                // The split view takes each column's minimum size from its content at a zero
                // proposal. At zero width the banners' wrapping text (StatusBanner) is one glyph
                // per line, thousands of points tall, so the sidebar claimed a minimum far taller
                // than the window, and toggling the sidebar made AppKit loop until it raised
                // "more Update Constraints in Window passes than there are views in the window".
                // A minimum-only frame reports the proposal instead; the content is laid out at
                // the column's real size as before.
                .frame(minHeight: 0)
                #else
                .toolbar { sidebarToolbar }
                #endif
        } detail: {
            detail
        }
        .sheet(isPresented: Binding(get: { model.showsConnectSheet }, set: { model.showsConnectSheet = $0 })) {
            ManualConnectSheet()
        }
        #if os(iOS)
        .sheet(isPresented: $showingSettings) {
            SettingsSheet()
        }
        // A share with no device: one tap on a device sends it (`OutboxCoordinator.choose`).
        .sheet(item: Binding(get: { model.outbox?.picker }, set: { model.outbox?.picker = $0 }), onDismiss: {
            // Where the share just chosen for went, now that the sheet is gone.
            guard let place = model.outbox?.pickedPlace else { return }
            model.outbox?.pickedPlace = nil
            switch place {
            case .device(let peer): model.show(peer)
            case .list: model.showDeviceList()
            }
        }) { request in
            if let outbox = model.outbox {
                DevicePickerSheet(request: request, outbox: outbox)
            }
        }
        #endif
        .alert(model.alert?.title ?? "",
               isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
               presenting: model.alert) { _ in
            Button("OK") {}
        } message: { alert in
            Text(alert.message)
        }
        .confirmationDialog(model.forgetRequest.map { "Forget “\($0.title)”?" } ?? "",
                            isPresented: Binding(get: { model.forgetRequest != nil },
                                                 set: { if !$0 { model.forgetRequest = nil } }),
                            titleVisibility: .visible,
                            presenting: model.forgetRequest) { request in
            Button("Forget", role: .destructive) { model.forget(request) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(Self.forgetMessage(request))
        }
        // A tapped notification opens a device: nothing may cover its page.
        .onChange(of: model.revealRequest) {
            model.showsConnectSheet = false
            model.forgetRequest = nil
            #if os(iOS)
            showingSettings = false
            // A device's page, not the device list: the list is where a share opened for the
            // picker waits under it (`OutboxCoordinator.open`).
            if model.selectedPeer != nil { model.outbox?.picker = nil }
            #endif
        }
        #if os(macOS)
        .background(WindowReporter { model.mainWindow = $0 })
        #endif
    }

    @ViewBuilder private var detail: some View {
        if let id = model.selectedPeer, let peer = model.peers[id] {
            PeerDetail(peer: peer)
                .id(id)
        } else {
            ContentUnavailableView("No Device Selected",
                                   systemImage: "laptopcomputer.and.iphone",
                                   description: Text("Choose a device to send it files, or to see what it sent you."))
                #if os(macOS)
                // The same "+" in the same place as on a device's page (PeerDetail).
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) { ConnectToAddressButton() }
                }
                #endif
        }
    }

    #if os(iOS)
    /// Settings and "+" above the device list. On macOS that strip holds only the system's
    /// sidebar button, and "+" is in the window's main toolbar (`detail`, PeerDetail): above the
    /// sidebar, the labels of Icon and Text mode left no room for it beside the sidebar button,
    /// and it went into the toolbar's overflow menu.
    @ToolbarContentBuilder private var sidebarToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Settings", systemImage: "gearshape") { showingSettings = true }
        }
        ToolbarItem(placement: .primaryAction) {
            ConnectToAddressButton()
        }
    }
    #endif

    /// What the Forget confirmation says will go, and what stays.
    static func forgetMessage(_ request: ForgetRequest) -> String {
        var lines = ["Its messages and transfer list will be removed from this app. Received files stay where they are."]
        #if os(iOS)
        lines.append("It will also leave the share sheet's list.")
        switch request.shares.count {
        case 0: break
        case 1: lines.append("1 share waiting for it will be deleted.")
        case let n: lines.append("\(n) shares waiting for it will be deleted.")
        }
        #endif
        lines.append("If it is still on the network, it may appear again.")
        return lines.joined(separator: " ")
    }
}

/// Adds a device by its address (`ManualConnectSheet`).
struct ConnectToAddressButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        #if os(macOS)
        // A short toolbar label, as PeerDetail's: Icon and Text mode at the minimum width.
        Button("Connect", systemImage: "plus") { model.showsConnectSheet = true }
            .accessibilityLabel("Connect to Address")
            .help("Connect to Address: add a device by its IP address")
            // As File ▸ Connect to Address…: a registration needs the service running.
            .disabled(!model.isRunning)
        #else
        Button("Connect to Address", systemImage: "plus") { model.showsConnectSheet = true }
            .help("Add a device by its IP address")
        #endif
    }
}

#if os(macOS)
/// Hands the window that hosts it to `report`, once it is in one. The model needs the device
/// window itself to tell whether it is visible (minimised, covered, closed).
struct WindowReporter: NSViewRepresentable {
    let report: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReportingView {
        let view = ReportingView()
        view.report = report
        return view
    }

    func updateNSView(_ view: ReportingView, context: Context) {}

    final class ReportingView: NSView {
        var report: (@MainActor (NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report?(window)
        }
    }
}
#endif
