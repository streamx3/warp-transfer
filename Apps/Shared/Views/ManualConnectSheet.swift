// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import WarpCore

/// Adds a device by address, for networks where discovery does not reach.
struct ManualConnectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var connecting = false
    @State private var error: String?

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Address", text: $address, prompt: Text("192.168.1.20 or 192.168.1.20:42001"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.numbersAndPunctuation)
                        #endif
                        .onSubmit(connect)
                        .disabled(connecting)
                } footer: {
                    Text("Use this when a device does not appear on its own, for example on another subnet. Add a port only if the other device changed its registration port from 42001.")
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Connect to Address")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if connecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Connect", action: connect)
                            .disabled(trimmed.isEmpty)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 240)
        #endif
    }

    private func connect() {
        let target = trimmed
        guard !target.isEmpty, !connecting else { return }
        connecting = true
        error = nil
        Task {
            do {
                try await model.connect(toAddress: target)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            connecting = false
        }
    }
}
