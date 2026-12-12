import SwiftUI
#if canImport(Sparkle)
import Sparkle
#endif

@main
struct OpenDiskApp: App {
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
        .windowToolbarStyle(.unified)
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
        guard !ScanAccess.isSandboxed else { return }
        guard !hasCheckedFullDiskAccess else { return }
        hasCheckedFullDiskAccess = true

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.5))
            #if canImport(Sparkle)
            if MoveToApplications.promptIfNeeded() { return }
            #endif
            guard showPromptAtStartup else { return }
            FullDiskAccess.promptIfNotGranted(
                title: "Full Disk Access Required",
                message: "OpenDisk AI needs Full Disk Access to analyze all files and folders on your system. You can grant this permission in System Settings > Privacy & Security > Full Disk Access."
            )
        }
    }
}
