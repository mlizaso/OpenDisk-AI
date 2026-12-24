import SwiftUI
import UserNotifications

enum AIGrowthAlerts {
    static func request() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true
    }

    static func post(_ message: String) async {
        let content = UNMutableNotificationContent()
        content.title = "AI storage grew"
        content.body = message
        let request = UNNotificationRequest(identifier: "ai.storage.growth", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

struct AIMonitorSettings: View {
    @Bindable var preferences: AIPreferences
    @State private var denied = false
    @State private var requesting = false

    var body: some View {
        Section("AI scans") {
            Toggle("Scan when OpenDisk AI opens", isOn: $preferences.scanOnLaunch)
            Toggle("Include running Docker containers in new scans", isOn: $preferences.includeDocker)
            if let warning = preferences.dockerWarning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            Text("Changes apply to future scans, including hourly checks. They don’t clear current results or selections.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Storage monitoring") {
            Toggle("Show storage in the menu bar", isOn: $preferences.menuBar)
            Toggle("Rescan every hour while OpenDisk AI is running", isOn: $preferences.hourly)
            Text("Hourly checks pause during cleanup, with items selected, and while viewing deep scans, folder-only scans or review panels.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Keep local size history for up to 30 days", isOn: $preferences.trackHistory)
            Text("Stores totals by tool and location. Turning this off clears the history.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Notify me when AI storage grows", isOn: Binding(
                get: { preferences.notify },
                set: { enabled in
                    denied = false
                    guard enabled else { preferences.notify = false; return }
                    requesting = true
                    Task {
                        let granted = await AIGrowthAlerts.request()
                        denied = !granted
                        preferences.notify = granted && preferences.trackHistory
                        requesting = false
                    }
                }
            ))
            .disabled(!preferences.trackHistory || requesting)
            if denied {
                Text("Allow notifications for OpenDisk AI in System Settings and try again.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if preferences.notify {
                Picker("Total growth since the previous scan", selection: $preferences.thresholdMB) {
                    ForEach([100, 500, 1000, 5000, 10000], id: \.self) { value in
                        Text(ByteFormatter.formatFileSize(Int64(value) * 1_000_000)).tag(value)
                    }
                }
                Text("Adds increases across comparable locations. Skips incomplete scans.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct AIMonitorMenu: View {
    let workspace: AIWorkspace
    @Environment(\.openWindow) private var openWindow
    @State private var capacity: VolumeCapacity?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("OpenDisk AI", systemImage: "internaldrive").font(.headline)
            if let capacity, capacity.total > 0 {
                ProgressView(value: Double(capacity.used), total: Double(capacity.total))
                Text("\(ByteFormatter.formatFileSize(capacity.available)) available on Mac")
            }
            Divider()
            if workspace.busy {
                Text("Updating inventory…")
            } else if let date = workspace.lastScan, !workspace.cancelled {
                Text("\(ByteFormatter.formatFileSize(workspace.allItems.totalBytes)) in AI files")
                    .fontWeight(.medium)
                Text("\(workspace.scanMode.title) · \(date, style: .relative) ago").foregroundStyle(.secondary)
            } else {
                Text(workspace.cancelled ? "Scan stopped" : "No scan yet")
            }
            if !workspace.notices.isEmpty {
                Label("Check scan coverage", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if workspace.preferences.notify, let notice = workspace.growthNotice { Text(notice) }
            HStack {
                Button("Open app") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button(workspace.scanMode == .folders ? "Rescan folders" : "Rescan") {
                    if workspace.scanMode == .folders { workspace.scanFolders() }
                    else { workspace.start(deep: workspace.scanMode == .deep) }
                }
                .disabled(workspace.busy || !workspace.selection.isEmpty || workspace.panel != nil ||
                          (workspace.scanMode == .folders && !workspace.canScanFolders))
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.disabled(workspace.removalCount > 0)
            }
        }
        .frame(width: 265, alignment: .leading)
        .padding()
        .task {
            repeat {
                capacity = await Task.detached { DeviceMonitor.volumeCapacity(ofPath: "/") }.value
                try? await Task.sleep(for: .seconds(15))
            } while !Task.isCancelled
        }
    }
}
