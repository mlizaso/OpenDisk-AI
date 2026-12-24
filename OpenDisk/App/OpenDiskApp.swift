import SwiftUI
#if canImport(Sparkle)
import Sparkle
#endif

#if !SWIFT_PACKAGE
@main
#endif
struct OpenDiskApp: App {
    @NSApplicationDelegateAdaptor(LaunchDelegate.self) private var launchDelegate
    @AppStorage("fda_show_prompt_at_startup") private var showPromptAtStartup = false
    @State private var hasCheckedFullDiskAccess = false
    @State private var workspace = makeWorkspace()
    @State private var monitorTask: Task<Void, Never>?

    #if canImport(Sparkle)
    private let checkForUpdatesViewModel: CheckForUpdatesViewModel?

    init() {
        checkForUpdatesViewModel = SoftwareUpdater.controller.map {
            CheckForUpdatesViewModel(updater: $0.updater)
        }
    }
    #endif

    var body: some Scene {
        @Bindable var preferences = workspace.preferences
        Window("OpenDisk AI", id: "main") {
            ContentView(workspace: workspace)
                .onAppear(perform: checkFullDiskAccessAtStartup)
                .onAppear(perform: startMonitoring)
        }
        .windowStyle(.titleBar)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .windowToolbarStyle(.unifiedCompact)
        .defaultSize(width: 1110, height: 748)
        .windowResizability(.contentSize)
        .commands {
            ToolbarCommands()
            #if canImport(Sparkle)
            CommandGroup(after: .appInfo) {
                if let checkForUpdatesViewModel, let controller = SoftwareUpdater.controller {
                    CheckForUpdatesView(viewModel: checkForUpdatesViewModel, updater: controller.updater)
                }
            }
            #endif
        }

        Settings {
            SettingsView(preferences: preferences)
        }

        MenuBarExtra("OpenDisk AI", systemImage: "internaldrive", isInserted: $preferences.menuBar) {
            AIMonitorMenu(workspace: workspace)
        }
        .menuBarExtraStyle(.window)
    }

    private func startMonitoring() {
        guard !ScanAccess.isSandboxed, !Self.isTesting, monitorTask == nil else { return }
        monitorTask = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3600)) } catch { return }
                guard workspace.preferences.hourly, !workspace.busy, workspace.selection.isEmpty,
                      workspace.panel == nil, workspace.scanMode == .quick else { continue }
                workspace.start()
            }
        }
    }

    private func checkFullDiskAccessAtStartup() {
        guard !ScanAccess.isSandboxed, !Self.isTesting else { return }
        guard !hasCheckedFullDiskAccess else { return }
        hasCheckedFullDiskAccess = true

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.5))
            #if canImport(Sparkle)
            if SoftwareUpdater.controller != nil && MoveToApplications.promptIfNeeded() { return }
            #endif
            guard showPromptAtStartup else { return }
            FullDiskAccess.promptIfNotGranted(
                title: "Full Disk Access Required",
                message: "OpenDisk AI needs Full Disk Access to analyze all files and folders on your system. You can grant this permission in System Settings > Privacy & Security > Full Disk Access."
            )
        }
    }

    static var isTesting: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil || environment["OPENDISK_UI_TEST"] == "1"
    }

    private static func makeWorkspace() -> AIWorkspace {
        #if DEBUG
        if isTesting, let root = ProcessInfo.processInfo.environment["OPENDISK_UI_FIXTURE_ROOT"] {
            let mac = MacAIService(home: root, temporaryDirectories: []) { _ in throw CocoaError(.fileWriteNoPermission) }
            let fixture = AIWorkspace(mac: mac, docker: DockerAIService(executable: URL(filePath: "/nonexistent")))
            fixture.start()
            return fixture
        }
        #endif
        return AIWorkspace(defaults: isTesting || ScanAccess.isSandboxed ? nil : .standard)
    }
}

@MainActor
private final class LaunchDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A cold launch can finish with only the menu bar. Let SwiftUI present
        // its scene first, then send the normal Dock reopen request once.
        DispatchQueue.main.async {
            guard !NSApp.windows.contains(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) else {
                return
            }
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: .init())
        }
    }
}
