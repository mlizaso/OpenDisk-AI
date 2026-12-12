import SwiftUI
#if canImport(Sparkle)
import Sparkle
#endif

@main
struct OpenDiskApp: App {
    @NSApplicationDelegateAdaptor(LaunchDelegate.self) private var launchDelegate
    @AppStorage("fda_show_prompt_at_startup") private var showPromptAtStartup = false
    @State private var hasCheckedFullDiskAccess = false

    #if canImport(Sparkle)
    private let checkForUpdatesViewModel: CheckForUpdatesViewModel?

    init() {
        checkForUpdatesViewModel = SoftwareUpdater.controller.map {
            CheckForUpdatesViewModel(updater: $0.updater)
        }
    }
    #endif

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear(perform: checkFullDiskAccessAtStartup)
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
            SettingsView()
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
}

@MainActor
private final class LaunchDelegate: NSObject, NSApplicationDelegate {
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
