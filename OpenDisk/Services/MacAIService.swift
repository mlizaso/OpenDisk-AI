import Darwin
import Foundation

struct MacAIService: Sendable {
    private let locations: [(base: String, rules: [AIRule])]
    private let deepRoots: [String]
    private let temporaryRoots: Set<String>
    private let configuredHomes: Set<String>
    private let customRoots: Set<String>
    private let standardRoots: Set<String>
    private let trash: @Sendable (URL) throws -> Void

    init() {
        let local = Self.physicalPath(FileManager.default.temporaryDirectory.path)
        self.init(home: UserHome.path, temporaryDirectories: ["/private/tmp", local],
                  deepRoots: ["/"], environment: ProcessInfo.processInfo.environment) {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    // /tmp and /var are system aliases. Never resolve links under the artifact roots.
    private static func physicalPath(_ path: String) -> String {
        if path == "/tmp" || path.hasPrefix("/tmp/") || path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }

    init(home: String, temporaryDirectories: [String], deepRoots: [String] = [],
         environment: [String: String] = [:], trash: @escaping @Sendable (URL) throws -> Void) {
        temporaryRoots = Set(temporaryDirectories.map(Self.physicalPath))
        var locations = [(home, AIRule.homeRules + AIRule.macRules)]
            + Set(temporaryDirectories).map { ($0, AIRule.temporaryRules) }
        let standardBases = Set(locations.map { Self.physicalPath($0.0) })
        standardRoots = Set(locations.flatMap { base, rules in
            rules.map { Self.physicalPath(base + "/" + $0.relativePath).lowercased() }
        })
        var configured = Set<String>()
        var custom = Set<String>()
        // Register outer stores first so the nested-home policy is independent of tool order.
        let overrides = [("CODEX_HOME", ".codex"), ("CLAUDE_CONFIG_DIR", ".claude"), ("XDG_CACHE_HOME", ".cache")].compactMap {
            key, prefix -> (String, String)? in
            guard let raw = environment[key], raw.hasPrefix("/") else { return nil }
            return (URL(filePath: raw).standardizedFileURL.path, prefix)
        }
        for (path, prefix) in overrides.sorted(by: { Self.physicalPath($0.0).count < Self.physicalPath($1.0).count }) {
            let physical = Self.physicalPath(path)
            // Resolve aliases only to reserve them. Discovery still refuses symlink traversal.
            let reserved = Self.physicalPath(URL(filePath: path).resolvingSymlinksInPath().path).lowercased()
            configured.insert(reserved)
            configured.insert(physical.lowercased())
            // A temporary workspace can itself be the tool's home. Apply only
            // dedicated subpaths there, never the catch-all children rule.
            for index in locations.indices {
                let base = locations[index].0
                locations[index].1.removeAll { rule in
                    configured.contains(Self.physicalPath(base + "/" + rule.relativePath).lowercased())
                }
            }
            // Recursive transcript rules prune nested homes. Aggregate items already
            // account for their entire subtree and must not be counted a second time.
            let existing = locations.flatMap { base, rules in
                rules.map { (path: Self.physicalPath(base + "/" + $0.relativePath), layout: $0.layout) }
            }
            guard path != "/", physical != Self.physicalPath(home + "/" + prefix),
                  !standardBases.contains(physical),
                  !existing.contains(where: { $0.layout != .files && physical.hasPrefix($0.path + "/") })
            else { continue }
            // The environment can point at an arbitrary directory. A generic name like
            // "cache" is not sufficient evidence to make a relocated entry removable.
            let rules = AIRule.homeRules.filter { $0.relativePath.hasPrefix(prefix + "/") }.map {
                AIRule($0.tool, $0.kind, String($0.relativePath.dropFirst(prefix.count + 1)),
                       $0.layout, reviewOnly: true)
            }.filter { rule in
                let candidate = physical + "/" + rule.relativePath
                return !existing.contains { $0.path == candidate || $0.path.hasPrefix(candidate + "/") }
            }
            locations.append((path, rules))
            custom.insert(physical.lowercased())
            custom.insert(reserved)
        }
        self.locations = locations
        self.customRoots = custom
        self.deepRoots = deepRoots
        self.configuredHomes = configured
        self.trash = trash
    }

    func scan(deep: Bool = false, progress: (@Sendable (Int) -> Void)? = nil) async -> AIReport {
        inventory(deep: deep, progress: progress)
    }

    func remove(_ item: AIItem) async throws {
        guard item.target == .mac, item.blockedReason == nil,
              let current = inventory(deep: true, only: item.path).items.first,
              current == item, current.blockedReason == nil,
              current.path.utf8.elementsEqual(item.path.utf8) else {
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSLocalizedDescriptionKey: "This item changed or is protected. Scan again before cleaning."
            ])
        }
        try Task.checkCancellation()
        try trash(URL(filePath: current.path, directoryHint: .inferFromPath))
    }

    // Reuse discovery for deletion, following only the selected branch of the inventory.
    private func inventory(deep: Bool, only selected: String? = nil,
                           progress: (@Sendable (Int) -> Void)? = nil) -> AIReport {
        var report = AIReport(target: .mac)
        for (base, rules) in locations {
            for rule in rules {
                if Task.isCancelled { return report }
                let path = base + "/" + rule.relativePath
                if let selected, selected != path && !selected.hasPrefix(path + "/") { continue }
                do {
                    let device = try Entry.read(base).info.st_dev
                    var root = base
                    var folder: Entry?
                    var parents: [Entry] = []
                    for part in rule.relativePath.split(separator: "/") {
                        var marker = stat()
                        guard fstatat(AT_FDCWD, Self.physicalPath(root) + "/.git", &marker,
                                      AT_SYMLINK_NOFOLLOW_ANY) != 0, errno == ENOENT else {
                            throw CocoaError(.fileReadNoPermission)
                        }
                        root += "/" + part
                        let entry = try Entry.read(root)
                        let file = root == path && rule.layout == .file
                        guard entry.info.st_dev == device, entry.isOwned,
                              file ? entry.isFile : entry.isDirectory else {
                            throw CocoaError(.fileReadNoPermission)
                        }
                        if selected != nil && root != path { parents.append(entry) }
                        folder = entry
                    }
                    guard let folder else { continue }

                    try collect(folder, rule: rule, only: selected, parents: parents, into: &report)
                } catch is CancellationError {
                    return report
                } catch POSIXError.ENOENT {
                    // Most users only have a few of the supported tools installed.
                } catch {
                    report.warnings.append("Could not fully scan \(path). \(error.localizedDescription)")
                }
            }
        }
        if deep && (selected == nil || report.items.isEmpty) {
            discover(only: selected, into: &report, progress: progress)
        }
        return report
    }

    private func collect(_ root: Entry, rule: AIRule, only selected: String?,
                         parents: [Entry] = [], protection: String? = nil, into report: inout AIReport) throws {
        // A failed listing only loses that branch. Revalidation still requires
        // complete evidence and never substitutes an empty listing on error.
        func candidates(in folder: Entry, session: Bool = false) throws -> [Entry]? {
            do {
                return try folder.children(only: session ? nil : selected, skipRepositories: !session) { error in
                    if selected != nil || session { throw error }
                    report.warnings.append("Could not inspect an item in \(folder.path).")
                }
            } catch {
                if selected != nil || error is CancellationError { throw error }
                report.warnings.append("Could not fully scan \(folder.path). \(error.localizedDescription)")
                return nil
            }
        }

        var ancestors = parents
        if let selected, selected != root.path { ancestors.append(root) }
        var pending = rule.layout == .directory || rule.layout == .file
            ? [root] : try candidates(in: root) ?? []
        while let entry = pending.popLast() {
            try Task.checkCancellation()
            guard entry.isOwned, entry.info.st_dev == root.info.st_dev else {
                report.warnings.append("Skipped a mount or another user's item in \(root.path).")
                continue
            }
            if rule.layout == .files {
                if entry.isDirectory {
                    // Don't reinterpret a nested tool home as session JSONL.
                    if configuredHomes.contains(Self.physicalPath(entry.path).lowercased()) { continue }
                    if selected != nil { ancestors.append(entry) }
                    pending += try candidates(in: entry) ?? []
                    continue
                }
                guard rule.acceptsFile(entry.path) else { continue }
            }
            // Keep scratch selectable without offering the entire session or its worktrees.
            if rule.relativePath == "apptec-agent", entry.isDirectory,
               !configuredHomes.contains(Self.physicalPath(entry.path).lowercased()),
               entry.path == root.path + "/" + entry.name {
                guard let contents = try candidates(in: entry, session: true) else { continue }
                if contents.contains(where: { $0.name.lowercased() == "worktrees" }),
                   !contents.contains(where: { $0.name.lowercased() == ".git" }) {
                    if selected != nil { ancestors.append(entry) }
                    pending += contents.filter { ["scratch", "worktrees"].contains($0.name.lowercased()) }
                    continue
                }
            }
            if let selected, selected != entry.path { continue }
            if entry.isDirectory || entry.isFile {
                let path = Self.physicalPath(entry.path).lowercased()
                let containsHome = configuredHomes.contains { $0 == path || $0.hasPrefix(path + "/") }
                // A relocated aggregate may surround a home already scanned by its own rules.
                if customRoots.contains(path) { continue }
                let item = try entry.item(rule: rule, revalidating: selected != nil,
                                          excluding: containsHome ? customRoots : [],
                                          protection: containsHome ? "Contains a configured agent home" : protection) {
                    report.warnings.append("Could not measure all contents of \(entry.path).")
                }
                // Reject new repository markers or replaced parents during expensive rechecks.
                for ancestor in ancestors.reversed() { try ancestor.verifyUnchanged() }
                report.items.append(item)
            }
        }
    }

    private func discover(only selected: String?, into report: inout AIReport,
                          progress: (@Sendable (Int) -> Void)?) {
        let rules = AIRule.homeRules + AIRule.macRules
        let byName = Dictionary(grouping: rules) { ($0.relativePath as NSString).lastPathComponent }
        let files = Set(rules.filter { $0.layout == .file }.map { ($0.relativePath as NSString).lastPathComponent })
        let codexStores = Set(AIRule.homeRules.filter {
            $0.reviewOnly && $0.layout == .file && $0.relativePath.hasPrefix(".codex/")
        }.map { ($0.relativePath as NSString).lastPathComponent })
        let markers = codexStores.union(["sessions", "archived_sessions", "history.jsonl", "projects", "file-history"])
        let known = standardRoots.union(locations.flatMap { base, rules in
            rules.map { Self.physicalPath(base + "/" + $0.relativePath).lowercased() }
        })
        let excluded: Set<String> = ["/dev", "/net", "/home", "/Network", "/Volumes", "/System/Volumes"]
        var skipped = 0
        var visited = 0
        for path in deepRoots {
            guard let root = try? Entry.read(path), root.isDirectory else {
                skipped += 1
                continue
            }
            var devices: Set<dev_t> = [root.info.st_dev]
            // macOS exposes the writable Data volume through firmlinks under /.
            if path == "/", let data = VolumeAttributes.deviceID(ofPath: "/System/Volumes/Data") {
                devices.insert(data)
            }
            var pending: [(Entry, String?)] = [(root, nil)]
            var parents: [Entry] = []
            while let (folder, inherited) = pending.popLast() {
                if Task.isCancelled { return }
                visited += 1
                if visited.isMultiple(of: 2_000) { progress?(visited) }
                do {
                    // Keep home markers visible during a selected-branch recheck. A copied home
                    // can now surround a previously eligible path.
                    let entries = try folder.children(only: selected, skipRepositories: selected != nil,
                                                      searchingFor: files, including: markers) { error in
                        if selected != nil { throw error }
                        skipped += 1
                    }
                    if selected != nil { parents.append(folder) }
                    let git = entries.contains { $0.name.lowercased() == ".git" }
                    let risk = inherited ?? (git ? "Inside a Git repository or worktree" : nil)
                    let temporary = temporaryRoots.contains(Self.physicalPath(folder.path))
                    let codex = entries.contains { $0.isFile && codexStores.contains($0.name) } &&
                        entries.contains { $0.isDirectory && ($0.name == "sessions" || $0.name == "archived_sessions") }
                    let claude = entries.contains { $0.isFile && $0.name == "history.jsonl" } &&
                        entries.contains { $0.isDirectory && $0.name == "projects" } &&
                        entries.contains { $0.isDirectory && $0.name == "file-history" }
                    for entry in entries {
                        try Task.checkCancellation()
                        if let selected, selected != entry.path && !selected.hasPrefix(entry.path + "/") { continue }
                        let physical = Self.physicalPath(entry.path).lowercased()
                        guard devices.contains(entry.info.st_dev), entry.isDirectory || entry.isFile,
                              !excluded.contains(entry.path), !known.contains(physical), !customRoots.contains(physical),
                              entry.name.lowercased() != ".git", entry.name != ".Trash",
                              entry.name != ".Trashes" else { continue }
                        guard entry.isOwned || entry.info.st_uid == 0 else {
                            if entry.isDirectory { skipped += 1 }
                            continue
                        }

                        let candidates = byName[entry.name] ?? []
                        if let rule = candidates.first(where: {
                            entry.path.hasSuffix("/" + $0.relativePath) && ($0.layout == .file) == entry.isFile
                        }) {
                            guard entry.isOwned else { continue }
                            let base = String(entry.path.dropLast(rule.relativePath.count + 1))
                            let owned = !base.isEmpty && (try? Entry.read(base).isOwned) == true
                            let reason = risk ?? (owned ? nil : "Outside a user-owned location")
                            try collect(entry, rule: rule, only: selected, parents: parents,
                                        protection: reason, into: &report)
                        } else if let rule = candidates.first(where: {
                            guard ($0.layout == .file) == entry.isFile else { return false }
                            return ($0.reviewOnly && entry.isFile) ||
                                (codex && $0.relativePath == ".codex/" + entry.name) ||
                                (claude && $0.relativePath == ".claude/" + entry.name)
                        }) ?? entry.possibleArtifact(in: folder, siblings: entries, temporary: temporary) {
                            if selected == nil && entry.isOwned {
                                try collect(entry, rule: rule, only: nil,
                                            protection: "Possible AI artifact. Review its location manually.", into: &report)
                            }
                        } else if entry.isDirectory {
                            let reason = risk ?? (entry.name.hasSuffix(".app") ? "Inside an application" : nil)
                            pending.append((entry, reason))
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    skipped += 1
                }
            }
        }
        if skipped > 0 { report.warnings.append("Deep Scan could not fully inspect \(skipped) folders.") }
    }

    private struct Entry {
        let path: String
        let name: String
        let info: stat

        var isDirectory: Bool { info.st_mode & S_IFMT == S_IFDIR }
        var isFile: Bool { info.st_mode & S_IFMT == S_IFREG }
        var isOwned: Bool { info.st_uid == getuid() }

        // Finder launches do not inherit tool-specific shell variables. Recognize
        // tool-home markers even when a temporary directory has lost its override.
        private static let sensitiveNames: Set<String> = [
            "auth.json", ".credentials.json", "credentials.json", ".claude.json",
            "config.toml", "settings.json", ".env", ".ssh", ".gnupg", ".aws",
        ]
        private static let protectedStoreNames = Set(AIRule.protectedStoreNames.map { $0.lowercased() })
        private static let protectedDirectories = (AIRule.protectedDirectoryPaths + AIRule.macRules
            .filter { $0.reviewOnly && $0.layout != .file }
            .map(\.relativePath)).map { "/" + $0.lowercased() + "/" }

        private var insideProtectedDirectory: Bool {
            let location = path.lowercased() + (isDirectory ? "/" : "")
            return Self.protectedDirectories.contains { location.contains($0) }
        }

        func possibleArtifact(in parent: Entry, siblings: [Entry], temporary: Bool) -> AIRule? {
            if isFile, name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") {
                return AIRule("Codex", .sessions, name, .file)
            }
            guard isDirectory else { return nil }
            if name == "apptec-agent" || parent.name == "tmp",
               let rule = AIRule.temporaryRules.first(where: { $0.relativePath == name }) {
                return rule
            }
            if name == "scratch" {
                let group = ((parent.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                let agent = [parent.name, group].contains {
                    $0.hasSuffix("-agent") || $0.hasPrefix("agent-") || $0.hasPrefix("codex-") || $0.hasPrefix("claude-")
                }
                if agent || siblings.contains(where: { $0.isDirectory && $0.name == "worktrees" }) {
                    return AIRule("AI Agent", .scratch, name, .directory)
                }
            }
            if temporary || parent.name == "tmp", let separator = name.lastIndex(of: "-"),
               UInt32(name[name.index(after: separator)...]) != nil,
               let rule = AIRule.temporaryRules.first(where: { $0.relativePath == name[..<separator] }) {
                return AIRule(rule.tool, .scratch, name, .directory)
            }
            return nil
        }

        static func read(_ path: String) throws -> Entry {
            var info = stat()
            guard fstatat(AT_FDCWD, physicalPath(path), &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            return Entry(path: path, name: (path as NSString).lastPathComponent, info: info)
        }

        func verifyUnchanged() throws {
            var current = stat()
            guard fstatat(AT_FDCWD, physicalPath(path), &current, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  current.st_dev == info.st_dev, current.st_ino == info.st_ino,
                  current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else {
                throw POSIXError(.ESTALE)
            }
        }

        func children(only selected: String? = nil, skipRepositories: Bool = false,
                      searchingFor files: Set<String>? = nil, including markers: Set<String> = [],
                      onMissing: (Error) throws -> Void = { throw $0 }) throws -> [Entry] {
            let fd = open(physicalPath(path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard let directory = fdopendir(fd) else {
                let code = errno
                close(fd)
                throw POSIXError(.init(rawValue: code) ?? .EIO)
            }
            defer { closedir(directory) }

            var current = stat()
            guard fstat(fd, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino else {
                throw CocoaError(.fileReadUnknown)
            }
            var entries: [Entry] = []
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let record = readdir(directory) else {
                    guard errno == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                    break
                }
                let name = withUnsafeBytes(of: &record.pointee.d_name) {
                    String(bytes: $0.prefix(Int(record.pointee.d_namlen)), encoding: .utf8)
                }
                guard let name else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                if name == "." || name == ".." { continue }
                // Inspect every sibling before returning a selected branch, even during removal.
                if skipRepositories && name.lowercased() == ".git" { return [] }
                if let files, record.pointee.d_type != DT_UNKNOWN, record.pointee.d_type != DT_DIR,
                   !files.contains(name), !name.hasPrefix("rollout-"),
                   !(name.hasPrefix(".") && name.lowercased() == ".git") { continue }
                let child = path == "/" ? "/" + name : path + "/" + name
                if let selected, selected != child && !selected.hasPrefix(child + "/"), !markers.contains(name) { continue }
                var metadata = stat()
                guard fstatat(fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                    let error = POSIXError(.init(rawValue: errno) ?? .EIO)
                    if name.lowercased() == ".git" { throw error }
                    try onMissing(error)
                    continue
                }
                entries.append(Entry(path: child, name: name, info: metadata))
            }
            if selected != nil { try verifyUnchanged() }
            return entries
        }

        func item(rule: AIRule, revalidating: Bool, excluding homes: Set<String>, protection initial: String? = nil,
                  onIncomplete: () -> Void) throws -> AIItem {
            var bytes: Int64 = 0
            var latest = Date.distantPast
            var hash = Hasher()
            var protection = initial ?? (rule.reviewOnly ? "Review only. May contain personal or app data." : nil)
            var incomplete = false
            var links = Set<ino_t>()
            var pending = [self]
            var verification: [Entry] = []
            while let entry = pending.popLast() {
                try Task.checkCancellation()
                if !homes.isEmpty && homes.contains(physicalPath(entry.path).lowercased()) { continue }
                let s = entry.info
                guard s.st_dev == info.st_dev, entry.isOwned else {
                    incomplete = true
                    protection = "Contains a mount or another user's files"
                    continue
                }
                let name = entry.name.lowercased()
                if name == ".git" || (rule.relativePath == "apptec-agent" && name == "worktrees") {
                    protection = "Contains a Git repository or worktree"
                }
                if Self.sensitiveNames.contains(name) {
                    protection = "Contains possible credentials or configuration"
                }
                // Aggregates visit each directory. A transcript item starts at the file itself.
                if protection == nil,
                   (entry.isFile && Self.protectedStoreNames.contains(name)) ||
                   ((entry.isDirectory || isFile) && entry.insideProtectedDirectory) {
                    protection = "Contains read-only app or recovery data"
                }

                // Include inode and nanosecond change time to detect same-size edits and replacements.
                hash.combine(entry.path)
                hash.combine(s.st_dev)
                hash.combine(s.st_ino)
                hash.combine(s.st_ctimespec.tv_sec)
                hash.combine(s.st_ctimespec.tv_nsec)
                hash.combine(s.st_mtimespec.tv_sec)
                hash.combine(s.st_mtimespec.tv_nsec)
                hash.combine(s.st_size)
                let time = Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9
                latest = max(latest, Date(timeIntervalSince1970: time))
                if revalidating && (entry.isFile || entry.isDirectory) { verification.append(entry) }
                if entry.isDirectory {
                    do {
                        let children = try entry.children { error in
                            if revalidating { throw error }
                            incomplete = true
                            protection = "Some contents could not be checked"
                        }
                        pending += children.sorted { $0.name < $1.name }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        incomplete = true
                        protection = "Some contents could not be checked"
                    }
                } else if entry.isFile {
                    if s.st_nlink == 1 || links.insert(s.st_ino).inserted {
                        bytes += s.st_blocks * 512
                    }
                } else if s.st_mode & S_IFMT != S_IFLNK {
                    protection = "Contains a special file"
                }
            }

            // A folder can gain a .git marker while scanning. An in-place edit can also
            // leave its parent unchanged. Check both, ending at the selected item.
            for entry in verification.reversed() {
                try Task.checkCancellation()
                try entry.verifyUnchanged()
            }

            if incomplete { onIncomplete() }
            return AIItem(
                target: .mac, tool: rule.tool, kind: rule.kind, path: path,
                bytes: bytes, modified: latest, fingerprint: String(hash.finalize()), protection: protection
            )
        }
    }
}
