import SwiftUI

struct ContentView: View {
    @State private var deviceMonitor = DeviceMonitor()
    @State private var scanAccess = ScanAccess()
    @State private var path = NavigationPath()
    let workspace: AIWorkspace

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if ScanAccess.isSandboxed {
                    picker
                } else {
                    AICleanupView(workspace: workspace, disk: deviceMonitor.devices.first { $0.path == "/" }) {
                        path.append(Route.disks)
                    }
                }
            }
            .navigationDestination(for: Route.self) { _ in picker }
            .navigationDestination(for: DeviceInfo.self) { device in
                DiskAnalysisView(
                    rootPath: device.path,
                    rootName: device.name,
                    totalUsedSpace: device.usedBytes
                )
            }
        }
        .environment(scanAccess)
        .onDisappear { workspace.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            Task { await deviceMonitor.refresh() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            Task { await deviceMonitor.refresh() }
        }
        .onChange(of: workspace.lastScan) { Task { await deviceMonitor.refresh() } }
    }

    private enum Route: Hashable { case disks }

    private var picker: some View {
        DevicePickerView(devices: deviceMonitor.devices) { path.append($0) }
            .task { await deviceMonitor.refresh() }
    }
}

#Preview {
    ContentView(workspace: AIWorkspace())
}
