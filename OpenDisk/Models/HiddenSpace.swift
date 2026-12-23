import Foundation

enum CleanableCacheCatalog {
    enum Kind: String {
        case cache = "Rebuildable cache"
        case download = "Large download"
        case model = "Model download"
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

    // A manually collected parent can include a costly download, too.
    static func kind(for file: CollectedFile) -> Kind? {
        let data = "/System/Volumes/Data"
        let path = file.path.hasPrefix(data + "/") ? String(file.path.dropFirst(data.count)) : file.path
        return locations.first {
            path == $0.path || path.hasPrefix($0.path + "/")
                || (file.isDirectory && $0.kind != .cache && $0.path.hasPrefix(path + "/"))
        }?.kind
    }

    static func defaultSelection(in files: [CollectedFile]) -> Set<String> {
        Set(files.compactMap { file in
            switch kind(for: file) {
            case .model, .download: nil
            case .cache, nil: file.path
            }
        })
    }
}
