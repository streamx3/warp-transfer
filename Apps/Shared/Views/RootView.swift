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
