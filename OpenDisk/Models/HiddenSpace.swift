import Foundation

enum CleanableCacheCatalog {
    enum Kind: String {
        case cache = "Rebuildable cache"
        case download = "Large download"
        case model = "Model download"
        case possibleModel = "Possible model weights"
    }

    struct Location {
        let name: String
        let path: String
        var kind: Kind = .cache
    }

    static let locations: [Location] = {
        let home = UserHome.path
        return [
            Location(name: "Homebrew Cache", path: home + "/Library/Caches/Homebrew"),
            Location(name: "npm Cache", path: home + "/.npm/_cacache"),
            Location(name: "Yarn Cache", path: home + "/Library/Caches/Yarn"),
            Location(name: "pnpm Store", path: home + "/Library/pnpm/store"),
            Location(name: "pip Cache", path: home + "/Library/Caches/pip"),
            Location(name: "Cargo Registry Cache", path: home + "/.cargo/registry/cache"),
            Location(name: "Go Build Cache", path: home + "/Library/Caches/go-build"),
            Location(name: "Go Module Cache", path: home + "/go/pkg/mod/cache"),
            Location(name: "Gradle Cache", path: home + "/.gradle/caches"),
            Location(name: "CocoaPods Cache", path: home + "/Library/Caches/CocoaPods"),
            Location(name: "Composer Cache", path: home + "/.composer/cache"),
            Location(name: "Xcode DerivedData", path: home + "/Library/Developer/Xcode/DerivedData"),
            Location(name: "Xcode iOS DeviceSupport", path: home + "/Library/Developer/Xcode/iOS DeviceSupport", kind: .download),
            Location(name: "Playwright Browsers", path: home + "/.cache/ms-playwright", kind: .download),
            Location(name: "Puppeteer Browsers", path: home + "/.cache/puppeteer", kind: .download),
            Location(name: "Chrome Cache", path: home + "/Library/Caches/Google/Chrome"),
            Location(name: "Safari Cache", path: home + "/Library/Caches/com.apple.Safari"),
            Location(name: "Hugging Face", path: home + "/.cache/huggingface/hub", kind: .model),
            Location(name: "PyTorch Checkpoints", path: home + "/.cache/torch/hub/checkpoints", kind: .model),
        ]
    }()

    // A manually collected store may be outside the home folder. Use the same
    // layouts as AI discovery without adding them to bulk cache suggestions.
    private static let modelRoots = (AIRule.homeRules + AIRule.macRules).filter { $0.kind == .models }
        .map { "/" + $0.relativePath.lowercased() + "/" }
    private static let dataDownloads = AIRule.homeRules.filter {
        ($0.tool == "Hugging Face" || $0.tool == "ModelScope") && $0.kind == .caches && $0.reviewOnly
    }.map { "/" + $0.relativePath.lowercased() + "/" }
    private static let downloadNames = Set((modelRoots + dataDownloads).compactMap {
        $0.split(separator: "/").last.map(String.init)
    })

    static func downloadRoot(_ path: String, named name: String) -> Kind? {
        guard downloadNames.contains(name.lowercased()) else { return nil }
        let directory = path.lowercased().directoryPrefix
        if modelRoots.contains(where: { directory.hasSuffix($0) }) { return .model }
        if dataDownloads.contains(where: { directory.hasSuffix($0) }) { return .download }
        return nil
    }

    // Library and Library/Caches are general-purpose folders. The queue
    // checks their actual contents before including a containing folder.
    private static let modelParents = Set(modelRoots.filter { !$0.hasPrefix("/library/") }.flatMap { root in
        let parts = root.split(separator: "/")
        return (1..<parts.count).map { "/" + parts.prefix($0).joined(separator: "/") + "/" }
    })
    private static let locationPrefixes = locations.map { (path: $0.path.lowercased().directoryPrefix, kind: $0.kind) }

    static func kind(for file: CollectedFile) -> Kind? {
        let data = "/system/volumes/data"
        let path = file.path.lowercased()
        let directory = (path.hasPrefix(data + "/") ? String(path.dropFirst(data.count)) : path).directoryPrefix
        if modelRoots.contains(where: { directory.contains($0) })
            || (file.isDirectory && modelParents.contains(where: { directory.hasSuffix($0) })) {
            return .model
        }
        if !file.isDirectory, AIRule.standaloneModel(named: (file.path as NSString).lastPathComponent) != nil {
            return .possibleModel
        }
        if dataDownloads.contains(where: { directory.contains($0) }) { return .download }
        return locationPrefixes.first {
            directory.hasPrefix($0.path)
                || (file.isDirectory && $0.kind != .cache && $0.path.hasPrefix(directory))
        }?.kind
    }

    static func defaultSelection(in files: [CollectedFile]) -> Set<String> {
        Set(files.compactMap { file in
            switch kind(for: file) {
            case .model, .possibleModel, .download: nil
            case .cache, nil: file.path
            }
        })
    }
}
