import SwiftUI

struct CredentialSyncSection: View {
    @Binding var enabled: Bool
    @Binding var busy: Bool
    @State private var confirming = false
    @State private var error: CredentialSyncError?

    var body: some View {
        StockbarSettingsSection("iCloud Keychain", footer: "Requires Passwords & Keychain in iCloud settings on each Mac. Apple handles delivery. Portfolios, connection activation and sync preferences stay on this Mac.") {
            StockbarSettingsRow(
                "Sync credentials",
                detail: "Share market-data keys, Trading 212 key pairs and your Folync address and token with personal Stockbar builds on your Apple Account. Removing a synced credential removes it on your other synced Macs too."
            ) {
                if busy { ProgressView().controlSize(.small) }
                Toggle("Sync credentials", isOn: Binding(get: { enabled }, set: { _ in confirming = true }))
            }
            if let error {
                Text(error.localizedDescription)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .confirmationDialog(
            enabled ? "Keep credentials on this Mac?" : "Copy saved credentials to iCloud Keychain?",
            isPresented: $confirming, titleVisibility: .visible
        ) {
            Button(enabled ? "Copy to This Mac and Turn Off" : "Copy and Turn On") { change(to: !enabled) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(enabled
                 ? "Synced credentials replace matching local keys. This Mac will also use any keys still saved only here. Other Macs keep syncing. Unsaved connection edits will be cleared."
                 : "Stockbar will copy missing credentials and use iCloud Keychain. Your existing local copy stays on this Mac. Save any pending connection edits first.")
        }
    }

    private func change(to requested: Bool) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try CredentialVault.changeSyncSetting(to: requested)
                }.value
                enabled = requested
            } catch {
                self.error = (error as? CredentialSyncError) ?? .unavailable
            }
        }
    }
}
