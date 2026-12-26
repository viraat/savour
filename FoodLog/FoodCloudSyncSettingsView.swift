import SwiftUI

struct FoodCloudSyncSettingsView: View {
    @AppStorage(FoodCloudSyncConfiguration.enabledKey) private var requested = false
    @StateObject private var monitor = FoodCloudSyncMonitor.shared
    @State private var confirmEnable = false
    @State private var confirmDisable = false

    private var supported: Bool { Bundle.main.bundleIdentifier == FoodCloudSyncConfiguration.bundleIdentifier }
    private var needsRestart: Bool { requested != monitor.enabledForThisLaunch }
    private var isRunning: Bool { supported && requested && monitor.enabledForThisLaunch }

    /// Only what the switch and the last sync time don't already say.
    private var status: String? {
        if !supported { return "Not available in this version of Savour" }
        if needsRestart { return "Restart Savour to apply" }
        return isRunning && !monitor.isUpToDate ? monitor.status : nil
    }

    var body: some View {
        Form {
            Section {
                Toggle("Sync with iCloud", isOn: Binding(
                    get: { requested },
                    set: { enabled in
                        if enabled { confirmEnable = true } else { confirmDisable = true }
                    }
                ))
                .disabled(!supported)
                .accessibilityIdentifier("icloud-sync-enabled")
            } footer: {
                Text("Keeps your meals, photos, places and people the same on all your devices. Drafts and settings stay on this device.\n\nDeleting an entry deletes it on every device. If you edit the same entry on two devices, the latest edit is kept. Sync isn’t a backup, so export one if you want a separate copy.")
            }
            if status != nil || isRunning {
                Section {
                    if let status {
                        LabeledContent("Status", value: status)
                            .accessibilityIdentifier("icloud-sync-status")
                    }
                    if isRunning, let date = monitor.lastTransfer {
                        LabeledContent("Last sync") {
                            if Date().timeIntervalSince(date) < 86_400 {
                                Text(date, format: .relative(presentation: .named))
                            } else {
                                Text(date, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        .accessibilityIdentifier("icloud-last-sync")
                    }
                    if isRunning, let issue = monitor.issue {
                        Text(issue).foregroundStyle(.secondary)
                    }
                } footer: {
                    if needsRestart {
                        Text("Close Savour from the app switcher, then open it again.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .textCase(nil)
        .scrollContentBackground(.hidden)
        .background(FoodTheme.background)
        .navigationTitle("iCloud sync")
        .navigationBarTitleDisplayMode(.inline)
        .font(.body)
        .task { await monitor.refreshAccount() }
        .alert("Turn on iCloud sync?", isPresented: $confirmEnable) {
            Button("Turn On") { requested = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your entries, photos and people will be copied to your private iCloud storage. To start syncing, close Savour and open it again.")
        }
        .alert("Turn off iCloud sync?", isPresented: $confirmDisable) {
            Button("Turn Off") {
                requested = false
                monitor.clearLastTransfer()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device stops syncing after you close Savour and open it again. Your entries stay here and in iCloud, and your other devices keep syncing.")
        }
    }
}
