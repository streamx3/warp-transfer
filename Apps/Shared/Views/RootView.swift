// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore

/// Device list on the left (or as the root on iPhone), the selected device on the right.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var showingConnect = false
    #if os(iOS)
    @State private var showingSettings = false
    #endif

    var body: some View {
        NavigationSplitView {
            PeerList()
                .navigationTitle("Devices")
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: 240, ideal: 290)
                // The split view takes each column's minimum size from its content at a zero
                // proposal. At zero width the banners' wrapping text (StatusBanner) is one glyph
                // per line, thousands of points tall, so the sidebar claimed a minimum far taller
                // than the window, and toggling the sidebar made AppKit loop until it raised
                // "more Update Constraints in Window passes than there are views in the window".
                // A minimum-only frame reports the proposal instead; the content is laid out at
                // the column's real size as before.
                .frame(minHeight: 0)
                #endif
                .toolbar { sidebarToolbar }
        } detail: {
            detail
        }
        .sheet(isPresented: $showingConnect) {
            ManualConnectSheet()
        }
        #if os(iOS)
        .sheet(isPresented: $showingSettings) {
            SettingsSheet()
        }
        #endif
        .alert(model.alert?.title ?? "",
               isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
               presenting: model.alert) { _ in
            Button("OK") {}
        } message: { alert in
            Text(alert.message)
        }
        // A tapped notification opens a device: nothing may cover its page.
        .onChange(of: model.revealRequest) {
            showingConnect = false
            #if os(iOS)
            showingSettings = false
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
        }
    }

    @ToolbarContentBuilder private var sidebarToolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) {
            Button("Settings", systemImage: "gearshape") { showingSettings = true }
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Button("Connect to Address", systemImage: "plus") { showingConnect = true }
                .help("Add a device by its IP address")
        }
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
