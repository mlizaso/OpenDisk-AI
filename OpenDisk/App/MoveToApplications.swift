#if canImport(Sparkle)
import AppKit

enum MoveToApplications {
    private static let suppressionKey = "move_to_applications_suppressed"

    @MainActor
    static func promptIfNeeded() -> Bool {
        #if DEBUG
        return false
        #else
        let sourceURL = Bundle.main.bundleURL

        guard !sourceURL.path.contains("/DerivedData/") else { return false }
        guard !sourceURL.path.contains("/AppTranslocation/") else { return false }
        guard !isInApplicationsFolder(sourceURL) else { return false }
        guard !UserDefaults.standard.bool(forKey: suppressionKey) else { return false }

        let alert = NSAlert()
        alert.messageText = "Move OpenDisk AI to your Applications folder?"
        alert.informativeText = "OpenDisk AI works best from the Applications folder. It will move itself and reopen."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: suppressionKey)
        }
        guard response == .alertFirstButtonReturn else { return false }

        guard let destination = performMove(from: sourceURL) else {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = "Couldn't Move OpenDisk AI"
            failure.informativeText = "Please quit OpenDisk AI and drag it into the Applications folder yourself."
            failure.runModal()
            return false
        }
        relaunch(at: destination)
        return true
        #endif
    }

    private static func isInApplicationsFolder(_ url: URL) -> Bool {
        url.deletingLastPathComponent().path.range(
            of: #"(^|/)Applications(/|$)"#, options: .regularExpression
        ) != nil
    }

    private static func performMove(from sourceURL: URL) -> URL? {
        let fm = FileManager.default
        var applicationsDirs = [URL(fileURLWithPath: "/Applications")]
        if let userApps = fm.urls(for: .applicationDirectory, in: .userDomainMask).first {
            applicationsDirs.append(userApps)
        }

        for dir in applicationsDirs {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            guard fm.isWritableFile(atPath: dir.path) else { continue }
            let destination = dir.appendingPathComponent(sourceURL.lastPathComponent)
            guard !fm.fileExists(atPath: destination.path) else { continue }
            do {
                try fm.moveItem(at: sourceURL, to: destination)
                return destination
            } catch {
                continue
            }
        }
        return nil
    }

    @MainActor
    private static func relaunch(at url: URL) {
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        let pid = ProcessInfo.processInfo.processIdentifier
        relauncher.arguments = [
            "-c",
            "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open \"$0\"",
            url.path,
        ]
        try? relauncher.run()
        NSApp.terminate(nil)
    }
}
#endif
