import Darwin
import Foundation

struct AIModelStore: Identifiable, Sendable {
    struct Version: Sendable {
        let name: String
        let bytes: Int64
        let sharedBytes: Int64
        let exclusiveBytes: Int64?
        let missingFiles: Int
    }

    let item: AIItem
    var id: String { item.id }
    var isStandalone: Bool { item.tool == AIRule.standaloneModelTool }
    var versions: [Version] = []
    var sharedBytes: Int64 = 0
    var externalSharedBytes: Int64 = 0
    var incompleteBytes: Int64 = 0
    var incompleteFiles = 0
    var unlistedBytes: Int64 = 0
    var unlistedFiles = 0
    var warning: String?

    var name: String {
        let name = (item.path as NSString).lastPathComponent
        if item.tool == "Ollama" { return name == "models" ? "Ollama" : "Ollama " + name }
        if item.tool == "Hugging Face", name == "blobs" { return "Shared blobs" }
        if item.tool == "Hugging Face", name == ".locks" { return "Hub locks" }
        if item.tool == "Hugging Face", name.hasPrefix("models--") {
            return String(name.dropFirst("models--".count)).replacingOccurrences(of: "--", with: "/")
        }
        return name
    }
}

enum AIModelService {
    private typealias Entry = MacAIService.Entry
    private typealias Entries = [String: Entry]
    private struct Manifest: Decodable {
        struct Blob: Decodable {
            let digest: String
            let size: Int64?
        }
        let config: Blob
        let layers: [Blob]
    }

    static func inspect(_ items: [AIItem], entryLimit: Int = .max) async -> [AIModelStore] {
        let limit = min(50_000, max(1, entryLimit))
        var stores: [AIModelStore] = []
        // Keep one verified shared-blob index at a time. Entries from another
        // hub, an omitted sibling or an unchecked container cannot supply files.
        let groups = Dictionary(grouping: items.filter { $0.kind == .models }) { item in
            guard item.target == .mac, item.tool == "Hugging Face" else { return "" }
            return MacAIService.physicalPath((item.path as NSString).deletingLastPathComponent)
        }
        for (hub, group) in groups {
            var siblings = group
            if !hub.isEmpty, let index = siblings.firstIndex(where: { $0.path.hasSuffix("/blobs") }) {
                siblings.swapAt(0, index)
            }
            var hubBlobs: Entries = [:]
            for item in siblings {
                if Task.isCancelled { return stores }
                // Filename matches have no store to inspect. Avoid opening
                // them or turning the observed size into a savings estimate.
                if item.tool == AIRule.standaloneModelTool {
                    stores.append(AIModelStore(item: item))
                    continue
                }
                guard item.target == .mac else {
                    stores.append(AIModelStore(item: item, warning: "Container inventory only"))
                    continue
                }
                guard !item.fingerprint.isEmpty else {
                    stores.append(AIModelStore(item: item, warning: "Inventory only. Run a full scan for store details."))
                    continue
                }
                do {
                    let (root, entries) = try verifiedEntries(item, limit: limit)
                    stores.append(try inspect(item, root: root, entries: entries, hubBlobs: hubBlobs))
                    if !hub.isEmpty, root.name == "blobs", root.isDirectory, item.protection != nil {
                        hubBlobs = entries
                    }
                } catch POSIXError.EFBIG {
                    stores.append(AIModelStore(item: item, warning: "Inspection is limited to \(limit.formatted()) entries per store."))
                } catch {
                    stores.append(AIModelStore(item: item, warning: "Details unavailable. Check access and rescan."))
                }
            }
        }
        return stores.sorted {
            $0.item.bytes == $1.item.bytes ? $0.id < $1.id : $0.item.bytes > $1.item.bytes
        }
    }

    private static func verifiedEntries(_ item: AIItem, limit: Int) throws -> (Entry, Entries) {
        guard item.path.hasPrefix("/"), !item.path.utf8.contains(0),
              !item.path.split(separator: "/").contains("..") else { throw POSIXError(.EINVAL) }
        let root = try Entry.read(item.path)
        var entries: Entries = [:]
        var incomplete = false
        // Reuse the scanner's no-follow walk and fingerprint. Never treat a replaced
        // folder, unreadable branch or nested mount as authoritative model metadata.
        let current = try root.item(rule: AIRule(item.tool, .models, root.name), revalidating: true,
                                    excluding: [], entryLimit: limit, observe: { entry in
            let relative = entry.path == root.path ? "" : String(entry.path.dropFirst(root.path.count + 1))
            entries[relative] = entry
        }) { incomplete = true }
        guard !incomplete, current.fingerprint == item.fingerprint, current.bytes == item.bytes else {
            throw POSIXError(.ESTALE)
        }
        return (root, entries)
    }

    private static func inspect(_ item: AIItem, root: Entry, entries: Entries, hubBlobs: Entries) throws -> AIModelStore {
        var store = AIModelStore(item: item)
        let splitOllama = item.tool == "Ollama" && !item.path.hasSuffix("/.ollama/models")
        if splitOllama { store.warning = "Configured Ollama location. Version details unavailable." }
        var sizes: [Entry.Identity: Int64] = [:]
        var versions: [String: Set<Entry.Identity>] = [:]
        var missing: [String: Int] = [:]
        var partial = Set<Entry.Identity>()
        var linked = Set<Entry.Identity>()
        var external = Set<Entry.Identity>()
        var budget = 16 * 1024 * 1024
        for (relative, entry) in entries {
            try Task.checkCancellation()
            if entry.isFile, entry.info.st_nlink > 1 { linked.insert(entry.identity) }
            let parts = relative.split(separator: "/")
            // An Ollama tag may itself end in ".part" or contain "-partial-".
            // Only blob downloads use these names as transfer markers.
            let downloads = item.tool != "Ollama" || (splitOllama ? root.name == "blobs" : parts.first == "blobs")
            if entry.isFile, downloads, isIncomplete(entry.name, ollama: item.tool == "Ollama") {
                if partial.insert(entry.identity).inserted { store.incompleteBytes += entry.info.st_blocks * 512 }
                continue
            }
            switch item.tool {
            case "Ollama":
                guard !splitOllama, parts.first == "manifests", !entry.isDirectory else { continue }
                guard parts.count == 5, let manifest = try? readManifest(entry, budget: &budget) else {
                    store.warning = "Some manifests could not be verified. Shared sizes may be incomplete."
                    continue
                }
                let name = "\(parts[1])/\(parts[2])/\(parts[3]):\(parts[4])"
                guard versions[name] == nil else {
                    store.warning = "Some manifest names overlap. Shared sizes may be incomplete."
                    continue
                }
                versions[name] = []
                for blob in [manifest.config] + manifest.layers {
                    let digest = blob.digest.dropFirst(7)
                    guard blob.digest.hasPrefix("sha256:"), validDigest(digest),
                          let file = entries["blobs/sha256-" + digest], file.isFile,
                          blob.size == nil || blob.size == file.info.st_size else {
                        missing[name, default: 0] += 1
                        continue
                    }
                    versions[name, default: []].insert(file.identity)
                    sizes[file.identity] = file.info.st_blocks * 512
                }
            case "Hugging Face":
                guard root.name != "blobs", root.name != ".locks", parts.first == "snapshots", parts.count >= 2 else { continue }
                let revision = String(parts[1])
                if entry.isDirectory {
                    if parts.count == 2, versions[revision] == nil { versions[revision] = [] }
                    continue
                }
                let file: Entry
                if entry.isFile {
                    file = entry
                } else if let blob = snapshotBlob(entry, depth: parts.count - 1, entries: entries, hubBlobs: hubBlobs) {
                    file = blob.entry
                    if blob.external { external.insert(file.identity) }
                } else {
                    missing[revision, default: 0] += 1
                    continue
                }
                versions[revision, default: []].insert(file.identity)
                sizes[file.identity] = file.info.st_blocks * 512
            default:
                guard entry.isFile else { continue }
                let ext = (entry.name as NSString).pathExtension.lowercased()
                guard ["gguf", "safetensors", "bin", "pt", "pth", "ckpt", "onnx"].contains(ext) else { continue }
                versions[relative.isEmpty ? entry.name : relative] = [entry.identity]
                sizes[entry.identity] = entry.info.st_blocks * 512
            }
        }
        store.incompleteFiles = partial.count
        var references: [Entry.Identity: Int] = [:]
        for files in versions.values {
            for file in files { references[file, default: 0] += 1 }
        }
        let shared = sizes.filter { references[$0.key, default: 0] > 1 || external.contains($0.key) }
        // The sibling store already accounts for these bytes in inventory totals.
        store.externalSharedBytes = external.reduce(0) { $0 + sizes[$1, default: 0] }
        store.sharedBytes = shared.values.reduce(0, +) - store.externalSharedBytes
        // An unreadable tag could reference any blob, even one appearing unique.
        // Hard links can also hold storage outside this store.
        let canEstimate = store.warning == nil && missing.isEmpty
        if item.tool == "Ollama", canEstimate, !versions.isEmpty {
            // Name and manifest evidence only. These files can still be in
            // use outside the observed tags, including by an active pull.
            for (relative, entry) in entries where entry.isFile && entry.info.st_nlink == 1 {
                guard relative.hasPrefix("blobs/sha256-"),
                      validDigest(relative.dropFirst("blobs/sha256-".count)),
                      references[entry.identity] == nil else { continue }
                store.unlistedFiles += 1
                store.unlistedBytes += entry.info.st_blocks * 512
            }
        }
        store.versions = versions.map { name, files in
            let exclusive = files.filter { shared[$0] == nil && !linked.contains($0) && !partial.contains($0) }
            return AIModelStore.Version(name: name, bytes: files.reduce(0) { $0 + sizes[$1, default: 0] },
                sharedBytes: files.reduce(0) { $0 + shared[$1, default: 0] },
                exclusiveBytes: canEstimate ? exclusive.reduce(0) { $0 + sizes[$1, default: 0] } : nil,
                missingFiles: missing[name, default: 0])
        }.sorted { $0.name < $1.name }
        return store
    }

    private static func isIncomplete(_ name: String, ollama: Bool = false) -> Bool {
        let lower = name.lowercased()
        if [".incomplete", ".partial", ".part", ".crdownload", ".download"].contains(where: lower.hasSuffix) {
            return true
        }
        guard ollama, lower.hasPrefix("sha256-"), validDigest(lower.dropFirst(7).prefix(64)) else { return false }
        let suffix = lower.dropFirst(7 + 64)
        if suffix == "-partial" { return true }
        let part = suffix.dropFirst("-partial-".count)
        return suffix.hasPrefix("-partial-") && !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func validDigest(_ digest: Substring) -> Bool {
        digest.utf8.count == 64 && digest.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    // Only small single-link Ollama manifests are eligible to be opened. Never
    // read model weights, config blobs, prompts or paths obtained from a manifest.
    private static func readManifest(_ entry: Entry, budget: inout Int) throws -> Manifest {
        let size = Int(entry.info.st_size)
        guard entry.isFile, entry.info.st_nlink == 1, size > 0, size <= min(budget, 512 * 1024) else {
            throw POSIXError(.EINVAL)
        }
        budget -= size
        let fd = open(MacAIService.physicalPath(entry.path), O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == entry.info.st_dev, info.st_ino == entry.info.st_ino,
              info.st_nlink == 1, info.st_size == entry.info.st_size,
              info.st_ctimespec.tv_sec == entry.info.st_ctimespec.tv_sec,
              info.st_ctimespec.tv_nsec == entry.info.st_ctimespec.tv_nsec else { throw POSIXError(.ESTALE) }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, size) }
        guard count == size else { throw POSIXError(.EIO) }
        try entry.verifyUnchanged()
        return try JSONDecoder().decode(Manifest.self, from: data)
    }

    private static func linkValue(_ link: Entry) -> String? {
        guard link.info.st_mode & S_IFMT == S_IFLNK else { return nil }
        let directory = (link.path as NSString).deletingLastPathComponent
        let fd = open(MacAIService.physicalPath(directory), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = readlinkat(fd, link.name, &bytes, Int(PATH_MAX))
        guard count > 0, count < bytes.count, (try? link.verifyUnchanged()) != nil,
              let value = String(bytes: bytes.prefix(count), encoding: .utf8) else { return nil }
        return value
    }

    // Resolve literal references only against previously verified entries. Never
    // traverse a link, open a .refs manifest or read any model weights.
    private static func snapshotBlob(_ link: Entry, depth: Int, entries: Entries,
                                     hubBlobs: Entries) -> (entry: Entry, external: Bool)? {
        guard let value = linkValue(link) else { return nil }
        let prefix = String(repeating: "../", count: depth) + "blobs/"
        let filename = value.dropFirst(prefix.count)
        guard value.hasPrefix(prefix), !filename.contains("/"),
              let blob = entries["blobs/" + filename], !isIncomplete(blob.name) else { return nil }
        if blob.isFile { return (blob, false) }
        guard !hubBlobs.isEmpty, let target = linkValue(blob), target.hasPrefix("../../blobs/") else { return nil }
        let path = target.dropFirst("../../blobs/".count)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, validDigest(parts[1]), parts[0] == parts[1].prefix(2),
              let shared = hubBlobs[String(path)], shared.isFile, shared.info.st_dev == link.info.st_dev,
              (try? shared.verifyUnchanged()) != nil else { return nil }
        return (shared, true)
    }
}
