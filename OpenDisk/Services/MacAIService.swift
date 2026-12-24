import Darwin
import Foundation

struct MacAIService: Sendable {
    // Input to the hashed history scope only. Never persist the paths themselves.
    let historyOverrides: [String]
    private let locations: [(base: String, rules: [AIRule])]
    private let deepRoots: [String]
    private let temporaryRoots: Set<String>
    private let configuredHomes: Set<String>
    private let customRoots: Set<String>
    private let directModelTools: [String: Set<String>]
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
    static func physicalPath(_ path: String) -> String {
        if path == "/tmp" || path == "/var" || path.hasPrefix("/tmp/") || path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }

    // Case alone cannot identify aliases on a case-sensitive volume.
    private static func sameLocation(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        guard lhs.lowercased() == rhs.lowercased(), let first = try? Entry.read(lhs),
              let second = try? Entry.read(rhs) else { return false }
        return first.identity == second.identity
    }

    private static func isDescendant(_ path: String, of root: String) -> Bool {
        if path.hasPrefix(root + "/") { return true }
        guard path.dropFirst(root.count).first == "/" else { return false }
        return sameLocation(String(path.prefix(root.count)), root)
    }

    init(home: String, temporaryDirectories: [String], deepRoots: [String] = [],
         environment: [String: String] = [:], trash: @escaping @Sendable (URL) throws -> Void) {
        temporaryRoots = Set(temporaryDirectories.map(Self.physicalPath))
        var locations = [(home, Self.macRules)]
            + Set(temporaryDirectories).map { ($0, AIRule.temporaryRules) }
        let standardBases = Set(locations.map { Self.physicalPath($0.0) })
        standardRoots = Set(locations.flatMap { base, rules in
            rules.map { Self.physicalPath(base + "/" + $0.relativePath).lowercased() }
        })
        var configured = Set<String>()
        var custom = Set<String>()
        var history: [String] = []
        // Reserve outer stores first. A whole home or its parent would hide
        // unrelated projects in deep scans. Never follow aliases for discovery.
        func validatedOverrides(_ variables: [(String, String)]) -> [(URL, String, Set<String>)] {
            variables.compactMap { key, value -> (URL, String, Set<String>)? in
                guard let raw = environment[key], let path = Self.normalizedFolder(raw, allowRoot: false) else { return nil }
                let url = URL(filePath: path).standardizedFileURL
                let resolved = Self.physicalPath(url.resolvingSymlinksInPath().path)
                let aliases = Set([Self.physicalPath(url.path), resolved])
                guard Self.normalizedFolder(resolved, allowRoot: false) != nil,
                      !standardBases.contains(where: { base in
                          aliases.contains { Self.sameLocation(base, $0) || Self.isDescendant(base, of: $0) }
                      }) else { return nil }
                return (url, value, aliases)
            }.sorted { Self.physicalPath($0.0.path).count < Self.physicalPath($1.0.path).count }
        }
        let overrides = validatedOverrides([
            ("CODEX_HOME", ".codex"), ("CLAUDE_CONFIG_DIR", ".claude"),
            ("COPILOT_HOME", ".copilot"), ("OPENCLAW_STATE_DIR", ".openclaw"),
            ("XDG_CACHE_HOME", ".cache"), ("XDG_DATA_HOME", ".local/share"),
            ("HF_HOME", ".cache/huggingface"), ("TORCH_HOME", ".cache/torch"),
            ("VLLM_CACHE_ROOT", ".cache/vllm")
        ])
        for (url, prefix, aliases) in overrides {
            let physical = Self.physicalPath(url.path)
            configured.formUnion(aliases.map { $0.lowercased() })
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
            guard !Self.sameLocation(physical, Self.physicalPath(home + "/" + prefix)),
                  !existing.contains(where: { $0.layout != .files && Self.isDescendant(physical, of: $0.path) })
            else { continue }
            history.append(prefix + "=" + physical)
            // The environment can point at an arbitrary directory. A generic name like
            // "cache" is not sufficient evidence to make a relocated entry removable.
            let rules = Self.macRules.filter { $0.relativePath.hasPrefix(prefix + "/") }.map {
                AIRule($0.tool, $0.kind, String($0.relativePath.dropFirst(prefix.count + 1)),
                       $0.layout, reviewOnly: true)
            }.filter { rule in
                let candidate = physical + "/" + rule.relativePath
                return !existing.contains {
                    Self.sameLocation($0.path, candidate) || Self.isDescendant($0.path, of: candidate) ||
                        ($0.layout != .files && Self.isDescendant(candidate, of: $0.path))
                }
            }
            locations.append((url.path, rules))
            custom.formUnion(aliases.map { $0.lowercased() })
        }
        // Direct model overrides point at the store itself. An override can
        // name a shared directory, so only identify dedicated children there.
        var models: [String: Set<String>] = [:]
        let stores = validatedOverrides([("OLLAMA_MODELS", "Ollama"), ("HF_HUB_CACHE", "Hugging Face")])
        for (url, tool, aliases) in stores {
            let path = Self.physicalPath(url.path)
            let defaultPath = tool == "Ollama" ? ".ollama/models" : ".cache/huggingface/hub"
            if !Self.sameLocation(path, Self.physicalPath(home + "/" + defaultPath)) {
                history.append(tool + "=" + path)
            }
            configured.formUnion(aliases.map { $0.lowercased() })
            if let shared = models.keys.first(where: { Self.sameLocation($0, path) }) {
                models[shared]?.insert(tool)
                continue
            }
            let existing = locations.flatMap { base, rules in
                rules.map { (path: Self.physicalPath(base + "/" + $0.relativePath), rule: $0) }
            }
            // A direct override can name the other tool's default store. Keep
            // the existing scan root, but restrict it to both tools' named children.
            let other = tool == "Ollama" ? "Hugging Face" : "Ollama"
            if let shared = existing.first(where: { location in
                location.rule.kind == .models && location.rule.tool == other &&
                    aliases.contains { Self.sameLocation($0, location.path) }
            }) {
                models[shared.path] = [tool, other]
                continue
            }
            guard !existing.contains(where: { location in
                aliases.contains { alias in
                    if Self.sameLocation(alias, location.path) { return location.rule.kind == .models }
                    guard location.rule.layout != .files, Self.isDescendant(alias, of: location.path) else { return false }
                    guard let tools = models[location.path] else { return true }
                    // Direct stores cover named children only. A neighboring
                    // model cache inside the same folder still needs its own scan.
                    let child = alias.dropFirst(location.path.count + 1).prefix { $0 != "/" }
                    return Entry.modelStore(named: String(child), in: tools) != nil
                }
            }) else { continue }
            // Never let an exact match with a generic scratch root enumerate
            // unrelated children as cleanup candidates.
            for index in locations.indices {
                let base = locations[index].0
                locations[index].1.removeAll {
                    let candidate = Self.physicalPath(base + "/" + $0.relativePath)
                    return aliases.contains { Self.sameLocation(candidate, $0) }
                }
            }
            let rule = AIRule(tool, .models, url.lastPathComponent, .children, reviewOnly: true)
            locations.append((url.deletingLastPathComponent().path, [rule]))
            models[path] = [tool]
            custom.formUnion(aliases.map { $0.lowercased() })
        }
        self.historyOverrides = history.sorted()
        self.locations = locations
        self.directModelTools = models
        self.customRoots = custom
        self.deepRoots = deepRoots
        self.configuredHomes = configured
        self.trash = trash
    }

    func scan(deep: Bool = false, additionalRoots: [String] = [],
              progress: (@Sendable (Int) -> Void)? = nil) async -> AIReport {
        inventory(deep: deep, additionalRoots: additionalRoots, progress: progress)
    }

    func scanFolders(_ roots: [String], progress: (@Sendable (Int) -> Void)? = nil) async -> AIReport {
        inventory(deep: false, additionalRoots: roots, foldersOnly: true, progress: progress)
    }

    func remove(_ item: AIItem, beforeTrash: @Sendable () throws -> Void = {}) async throws {
        guard item.target == .mac, item.blockedReason == nil,
              let current = inventory(deep: true, only: item.path).items.first,
              current == item, current.blockedReason == nil,
              current.path.utf8.elementsEqual(item.path.utf8) else {
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSLocalizedDescriptionKey: "This item changed or is protected. Scan again before cleaning."
            ])
        }
        try Task.checkCancellation()
        try beforeTrash()
        try trash(URL(filePath: current.path, directoryHint: .inferFromPath))
    }

    private enum Skip: Error { case repository }
    private static let openClaw = AIRule("OpenClaw", .sessions, AIRule.openClawRoot, .directory, reviewOnly: true)
    private static let agentFolder = (AIRule.openClawRoot as NSString).lastPathComponent
    private static func isAgentRoot(_ rule: AIRule) -> Bool {
        rule == openClaw || (rule.tool == openClaw.tool && rule.relativePath == agentFolder)
    }
    private static let macRules = AIRule.homeRules + AIRule.macRules + AIRule.projectRules + [openClaw]
    private static let ignored: Set<String> = [".git", ".trash", ".trashes"]
    private static let addedReason = "Added scan location. Review only."
    private static let instructions = AIRule.projectInstructionFiles + AIRule.projectInstructionDirectories
    private static let instructionRoots = Dictionary(grouping: instructions) { String($0.prefix { $0 != "/" }) }
    private static let projectNames = AIRule.projectMarkers.union(instructionRoots.keys)

    private func instructionProject(in folder: Entry, entries: [Entry], devices: Set<dev_t>? = nil) -> String? {
        for entry in entries {
            if entry.isFile, AIRule.projectMarkers.contains(entry.name) {
                // A project-local .claude/CLAUDE.md belongs to the parent project.
                if AIRule.projectInstructionFiles.contains(folder.name + "/" + entry.name) {
                    let parent = (folder.path as NSString).deletingLastPathComponent
                    return (parent as NSString).lastPathComponent
                }
                return folder.name
            }
            guard entry.isDirectory, let paths = Self.instructionRoots[entry.name], entry.isOwned,
                  devices?.contains(entry.info.st_dev) ?? (entry.info.st_dev == folder.info.st_dev) else { continue }
            if entry.name == ".claude" {
                // Personal rules do not turn the user's whole home into a project.
                let path = Self.physicalPath(entry.path).lowercased()
                if path == Self.physicalPath(locations[0].base + "/.claude").lowercased() ||
                    configuredHomes.contains(path) { continue }
            }
            let found = paths.contains { relative in
                if relative == entry.name { return true }
                guard let child = try? Entry.read(entry.path + relative.dropFirst(entry.name.count)) else { return false }
                // Preserve protection for Cursor rules managed by a different account.
                if entry.name == ".cursor" { return child.isDirectory }
                guard child.isOwned, entry.info.st_dev == child.info.st_dev else { return false }
                return AIRule.projectInstructionDirectories.contains(relative) ? child.isDirectory : child.isFile
            }
            if found { return folder.name }
        }
        return nil
    }

    static func normalizedFolder(_ raw: String, allowRoot: Bool) -> String? {
        let parts = raw.split(separator: "/")
        guard raw.hasPrefix("/"), allowRoot || !parts.isEmpty, !raw.utf8.contains(0),
              !parts.contains("."), !parts.contains(".."),
              !parts.contains(where: { ignored.contains($0.lowercased()) }) else { return nil }
        return "/" + parts.joined(separator: "/")
    }

    // Reuse discovery for deletion, following only the selected branch of the inventory.
    private func inventory(deep: Bool, only selected: String? = nil, additionalRoots: [String] = [],
                           foldersOnly: Bool = false,
                           progress: (@Sendable (Int) -> Void)? = nil) -> AIReport {
        var report = AIReport(target: .mac)
        var added = Set<String>()
        for raw in additionalRoots {
            if Task.isCancelled { return report }
            guard let path = Self.normalizedFolder(raw, allowRoot: !foldersOnly) else {
                report.coverage.append(AICoverage(path: raw, state: .excluded, detail: "Invalid or excluded path"))
                continue
            }
            added.insert(path)
        }
        if foldersOnly {
            // No prior home, temporary directory or startup volume walk.
            discover(roots: [], added: added, only: nil, foldersOnly: true, into: &report, progress: progress)
            report.protectItems(reason: Self.addedReason)
            return report
        }
        var scanned = Set<Entry.Identity>()
        for (index, location) in locations.enumerated() {
            let base = location.base
            var rules = location.rules
            // Workspace IDs are dynamic. Only the matched chat folders reserve
            // space in deep scans, never the editor's entire workspaceStorage.
            if index == 0 && selected == nil { rules += AIRule.macEditorStorage }
            let warningCount = report.warnings.count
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
                        if fstatat(AT_FDCWD, Self.physicalPath(root) + "/.git", &marker,
                                   AT_SYMLINK_NOFOLLOW_ANY) == 0 { throw Skip.repository }
                        guard errno == ENOENT else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                        root += "/" + part
                        let entry = try Entry.read(root)
                        if entry.info.st_mode & S_IFMT == S_IFLNK { throw POSIXError(.ELOOP) }
                        let file = root == path && rule.layout == .file
                        guard entry.info.st_dev == device, entry.isOwned,
                              file ? entry.isFile : entry.isDirectory else {
                            throw CocoaError(.fileReadNoPermission)
                        }
                        if selected != nil && root != path { parents.append(entry) }
                        folder = entry
                    }
                    guard let folder else { continue }
                    // Different home overrides can resolve to the same catalog
                    // folder. Keep distinct hard-linked files as individual rows.
                    if folder.isDirectory || folder.info.st_nlink == 1 {
                        guard scanned.insert(folder.identity).inserted else { continue }
                    }

                    try collect(folder, rule: rule, only: selected, parents: parents, added: added, deep: deep, into: &report)
                } catch is CancellationError {
                    return report
                } catch POSIXError.ENOENT {
                    // Most users only have a few of the supported tools installed.
                } catch Skip.repository {
                    report.coverage.append(AICoverage(path: path, state: .excluded, detail: "Inside a Git repository"))
                } catch POSIXError.ELOOP {
                    report.coverage.append(AICoverage(path: path, state: .excluded, detail: "Linked location"))
                } catch {
                    report.warnings.append("Could not fully scan \(path). \(error.localizedDescription)")
                    report.coverage.append(AICoverage(path: path, state: Self.failureState(error),
                                                      detail: error.localizedDescription))
                }
            }
            let partial = report.warnings.count > warningCount
            report.coverage.append(AICoverage(path: base, state: partial ? .limited : .checked,
                                              detail: "Checked \(rules.count) known AI locations"))
        }
        if (deep || !added.isEmpty) && (selected == nil || report.items.isEmpty) {
            discover(roots: deep ? deepRoots : [], added: added,
                     only: selected, into: &report, progress: progress)
        }
        return report
    }

    private static func failureState(_ error: Error) -> AICoverage.State {
        switch error {
        case POSIXError.EACCES, POSIXError.EPERM, CocoaError.fileReadNoPermission: .denied
        case POSIXError.ELOOP: .excluded
        case POSIXError.ENOENT, POSIXError.ENOTDIR: .unavailable
        default: .limited
        }
    }

    private func collectModel(_ entry: Entry, rule: AIRule, project: String?, into report: inout AIReport) throws {
        try collect(entry, rule: rule, only: nil, protection: "Review only. Possible model file.",
                    project: project, discovery: "Standalone model · matched filename extension only", into: &report)
    }

    private func collect(_ root: Entry, rule: AIRule, only selected: String?,
                         parents: [Entry] = [], protection: String? = nil, project: String? = nil,
                         discovery: String? = nil, added: Set<String> = [], deep: Bool = false,
                         foldersOnly: Bool = false, storeRoot: String? = nil,
                         into report: inout AIReport) throws {
        // Check each aggregate separately. Its siblings need not overlap the added folder.
        func overlapsAdded(_ entry: Entry) -> Bool {
            if foldersOnly { return true }
            guard !added.isEmpty else { return false }
            let path = Self.physicalPath(entry.path)
            return added.contains {
                let root = Self.physicalPath($0)
                return root == "/" || Self.isDescendant(path, of: root) ||
                    (entry.isDirectory && (Self.sameLocation(path, root) || Self.isDescendant(root, of: path)))
            }
        }

        // A failed listing only loses that branch. Revalidation still requires
        // complete evidence and never substitutes an empty listing on error.
        func candidates(in folder: Entry, session: Bool = false,
                        matching include: ((String, UInt8) -> Bool)? = nil) throws -> [Entry]? {
            do {
                return try folder.children(only: session ? nil : selected, skipRepositories: !session,
                                           matching: include, including: rule.layout == .files ? Self.projectNames : []) { error in
                    if selected != nil || session { throw error }
                    report.warnings.append("Could not inspect an item in \(folder.path).")
                }
            } catch Skip.repository {
                report.coverage.append(AICoverage(path: folder.path, state: .excluded, detail: "Git repository or worktree"))
                return nil
            } catch {
                if selected != nil || error is CancellationError { throw error }
                report.warnings.append("Could not fully scan \(folder.path). \(error.localizedDescription)")
                report.coverage.append(AICoverage(path: folder.path, state: Self.failureState(error),
                                                  detail: error.localizedDescription))
                return nil
            }
        }

        let storePath = storeRoot ?? root.path
        let agentRoot = Self.isAgentRoot(rule)
        var ancestors = parents
        var sessionProjects: [String: String] = [:]
        var transcriptParent: (path: Substring.UTF8View, protected: Bool, added: Bool)?
        if let selected, selected != root.path { ancestors.append(root) }
        var models = Set<String>()
        if !foldersOnly, rule.kind == .models && rule.layout != .file {
            // A cache may have appeared since the service was initialized.
            let path = Self.physicalPath(root.path)
            for (base, tools) in directModelTools where Self.sameLocation(base, path) {
                models.formUnion(tools)
            }
        }
        // Skip unrelated regular files before stat. Retain links, unknown
        // directory types and project markers for their normal checks.
        func transcriptCandidate(_ name: String, _ type: UInt8) -> Bool {
            if type != DT_REG || rule.acceptsFile(name) || AIRule.projectMarkers.contains(name) { return true }
            return selected == nil && (deep || !added.isEmpty) && AIRule.standaloneModel(named: name) != nil
        }

        var pending: [Entry] = []
        // Remember where each project's descendants end on the depth-first stack.
        // Siblings need no copies of the project name or per-file ancestor lookup.
        var transcriptProjects: [(siblings: Int, name: String, protected: Bool)] = []
        func enqueue(_ folder: Entry) throws {
            guard let entries = try candidates(in: folder, matching: rule.layout == .files ? transcriptCandidate : nil)
            else { return }
            if rule.layout == .files {
                if let marker = instructionProject(in: folder, entries: entries) {
                    transcriptProjects.append((pending.count, marker, true))
                } else if rule.tool == "Claude Code", project == nil, transcriptProjects.isEmpty,
                          folder.path == root.path + "/" + folder.name {
                    // Retain the project folder even in a renamed or configured Claude home.
                    transcriptProjects.append((pending.count, folder.name, false))
                }
            }
            if pending.isEmpty { pending = entries } else { pending += entries }
        }
        // A shared Ollama default is a collection of named stores, even
        // though a dedicated default normally has one aggregate row.
        if models.isEmpty && (rule.layout == .directory || rule.layout == .file) {
            pending.append(root)
        } else {
            try enqueue(root)
        }
        while let entry = pending.popLast() {
            try Task.checkCancellation()
            while let last = transcriptProjects.last, pending.count < last.siblings { transcriptProjects.removeLast() }
            let currentProject = transcriptProjects.last?.name ?? project
            if foldersOnly && Self.ignored.contains(entry.name.lowercased()) { continue }
            if entry.info.st_mode & S_IFMT == S_IFLNK {
                report.coverage.append(AICoverage(path: entry.path, state: .excluded, detail: "Linked item"))
                continue
            }
            guard entry.isOwned, entry.info.st_dev == root.info.st_dev else {
                report.warnings.append("Skipped a mount or another user's item in \(root.path).")
                continue
            }
            if agentRoot {
                // Only enumerate agent IDs and the prefixes of the named stores.
                // The rest of the agent's configuration is outside the inventory.
                guard selected == nil else { return }
                if entry.path == storePath {
                    pending += try candidates(in: entry) { name, type in
                        type != DT_REG && !Self.ignored.contains(name.lowercased())
                    } ?? []
                    continue
                }
                let parts = entry.path.dropFirst(storePath.count + 1).split(separator: "/", maxSplits: 1)
                guard let agent = parts.first else { continue }
                let path = parts.count == 2 ? String(parts[1]) : ""
                if let store = AIRule.openClawStores.first(where: { $0.relativePath == path }) {
                    guard store.layout == .file ? entry.isFile : entry.isDirectory else { continue }
                    try collect(entry, rule: store, only: nil, project: project,
                                discovery: "OpenClaw agent \(agent) · \(path)", foldersOnly: foldersOnly, into: &report)
                } else if entry.isDirectory {
                    let base = path.isEmpty ? "" : path + "/"
                    let names = Set(AIRule.openClawStores.compactMap { store -> String? in
                        guard store.relativePath.hasPrefix(base) else { return nil }
                        return String(store.relativePath.dropFirst(base.count).prefix { $0 != "/" })
                    })
                    if !names.isEmpty {
                        pending += try candidates(in: entry) { name, _ in names.contains(name) } ?? []
                    }
                }
                continue
            }
            if foldersOnly, entry.isDirectory, entry.path != root.path,
               customRoots.contains(Self.physicalPath(entry.path).lowercased()) {
                // A normal inventory checks configured homes separately. Here
                // only enter them when the walk actually reaches their directory.
                discover(roots: [], added: [entry.path], only: nil, foldersOnly: true, into: &report, progress: nil)
                continue
            }
            if !models.isEmpty {
                guard entry.isDirectory, let store = Entry.modelStore(named: entry.name, in: models) else { continue }
                try collect(entry, rule: store, only: selected, discovery: "Configured \(store.tool) store · \(entry.name)",
                            into: &report)
                continue
            }
            if rule.relativePath.hasSuffix("/workspaceStorage") {
                guard entry.isDirectory else { continue }
                if entry.path == root.path + "/" + entry.name {
                    pending += try candidates(in: entry) { name, _ in
                        AIRule.editorChatFolders.contains(name) || name.lowercased() == "github.copilot-chat"
                    } ?? []
                } else if entry.name.lowercased() == "github.copilot-chat" {
                    pending += try candidates(in: entry) { name, _ in AIRule.copilotChatFolders[name] != nil } ?? []
                } else if let chat = entry.editorChatRule {
                    try collect(entry, rule: chat, only: nil, foldersOnly: foldersOnly, into: &report)
                }
                continue
            }
            var protectedParent: Bool?
            var addedLocation = false
            if rule.layout == .files {
                if let selected, selected != entry.path && !selected.hasPrefix(entry.path + "/") { continue }
                if entry.isDirectory {
                    // Don't reinterpret a nested tool home as session JSONL.
                    if configuredHomes.contains(Self.physicalPath(entry.path).lowercased()) { continue }
                    if entry.path.hasSuffix("/" + AIRule.openClawRoot) {
                        try collect(entry, rule: Self.openClaw, only: selected, project: currentProject,
                                    foldersOnly: foldersOnly, into: &report)
                        continue
                    }
                    // Saved tool outputs sit beside the session transcript. Some
                    // are JSONL themselves, but they belong to the same result set.
                    if rule.tool == "Claude Code", entry.name == "tool-results" {
                        let parts = entry.path.dropFirst(storePath.count + 1).split(separator: "/")
                        if parts.count == 3, UUID(uuidString: String(parts[1])) != nil {
                            let outputs = AIRule(rule.tool, .sessions, entry.name, .directory, reviewOnly: true)
                            try collect(entry, rule: outputs, only: selected, project: currentProject ?? String(parts[0]),
                                        discovery: "Claude Code session · saved tool results",
                                        foldersOnly: foldersOnly, into: &report)
                            continue
                        }
                    }
                    if selected != nil { ancestors.append(entry) }
                    try enqueue(entry)
                    continue
                }
                guard rule.acceptsFile(entry.path) else {
                    // The general walk skips transcript roots. Check other names here
                    // while their metadata is already in hand, never during cleanup.
                    if selected == nil, entry.isFile, deep || !added.isEmpty,
                       let model = AIRule.standaloneModel(named: entry.name), deep || overlapsAdded(entry) {
                        try collectModel(entry, rule: model, project: currentProject, into: &report)
                    }
                    continue
                }
                // Only ancestor paths are shared. Each transcript still gets
                // its own filename, ownership, timestamp and fingerprint checks.
                if entry.isFile, !rule.reviewOnly, protection == nil {
                    let parent = entry.path.utf8.dropLast(entry.name.utf8.count)
                    if transcriptParent?.path.elementsEqual(parent) != true {
                        transcriptParent = (parent, entry.insideProtectedDirectory, overlapsAdded(entry))
                    }
                    protectedParent = transcriptParent?.protected
                    addedLocation = transcriptParent?.added == true
                }
            } else if !rule.reviewOnly && protection == nil {
                addedLocation = overlapsAdded(entry)
            }
            // Keep scratch selectable without offering the entire session or its worktrees.
            if rule.relativePath == "apptec-agent", entry.isDirectory,
               !configuredHomes.contains(Self.physicalPath(entry.path).lowercased()),
               entry.path == root.path + "/" + entry.name {
                guard let contents = try candidates(in: entry, session: true) else { continue }
                if let worktrees = contents.first(where: { $0.name.lowercased() == "worktrees" }),
                   !contents.contains(where: { $0.name.lowercased() == ".git" }) {
                    if selected != nil { ancestors.append(entry) }
                    sessionProjects[entry.path] = worktrees.singleProject(on: root.info.st_dev)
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
                let reason = addedLocation ? Self.addedReason : protection ??
                    (transcriptProjects.last?.protected == true ? "Inside an AI project" : nil)
                var nestedHomes = Set<String>()
                var item = try entry.item(rule: rule, revalidating: selected != nil,
                                          excluding: containsHome ? customRoots : [],
                                          protection: containsHome ? "Contains a configured agent home" : reason,
                                          protectedParent: protectedParent, foldersOnly: foldersOnly,
                                          onExcludedHome: { if foldersOnly { nestedHomes.insert($0.path) } }) {
                    report.warnings.append("Could not measure all contents of \(entry.path).")
                    report.coverage.append(AICoverage(path: entry.path, state: .limited,
                                                      detail: "Some files could not be measured"))
                }
                if !nestedHomes.isEmpty {
                    discover(roots: [], added: nestedHomes, only: nil, foldersOnly: true, into: &report, progress: nil)
                }
                let sessionProject = sessionProjects.isEmpty ? nil :
                    sessionProjects[(entry.path as NSString).deletingLastPathComponent]
                if rule.relativePath == "apptec-agent", entry.name.lowercased() == "worktrees" {
                    // Repositories can use the same branch name in different worktrees.
                    item.project = sessionProject
                } else {
                    item.project = sessionProject ?? currentProject ?? item.project
                    if item.project == nil, rule.relativePath == ".cursor/projects", entry.isDirectory {
                        item.project = entry.name
                    }
                }
                item.discovery = discovery ?? "Known \(rule.tool) location · \(rule.relativePath)"
                if sessionProject != nil { item.discovery? += " · Single project in worktrees" }
                // Reject new repository markers or replaced parents during expensive rechecks.
                for ancestor in ancestors.reversed() { try ancestor.verifyUnchanged() }
                report.items.append(item)
            }
        }
    }

    private func discover(roots: [String], added: Set<String>, only selected: String?, foldersOnly: Bool = false,
                          into report: inout AIReport,
                          progress: (@Sendable (Int) -> Void)?) {
        let rules = Self.macRules + AIRule.linuxRules
        let byName = Dictionary(grouping: rules) { ($0.relativePath as NSString).lastPathComponent }
        let files = Set(rules.filter { $0.layout == .file }.map { ($0.relativePath as NSString).lastPathComponent })
            .union(AIRule.projectMarkers)
        let codexStores = Set(AIRule.homeRules.filter {
            $0.reviewOnly && $0.layout == .file && $0.relativePath.hasPrefix(".codex/")
        }.map { ($0.relativePath as NSString).lastPathComponent })
        let markers = codexStores.union(Self.projectNames).union([
            "sessions", "archived_sessions", "history.jsonl", "projects", "file-history", "worktrees"
        ])
        let catalog = Dictionary(locations.flatMap { base, rules in
            rules.map { (Self.physicalPath(base + "/" + $0.relativePath), $0) }
        }, uniquingKeysWith: { first, _ in first })
        let spellings = foldersOnly ? Dictionary(catalog.keys.map { ($0.lowercased(), $0) },
                                                 uniquingKeysWith: { first, _ in first }) : [:]
        let known = standardRoots.union(catalog.keys.map { $0.lowercased() })
        let excluded: Set<String> = ["/dev", "/net", "/home", "/Network", "/Volumes", "/System/Volumes"]
        let addedReason = Self.addedReason
        let modelReason = "Inside a configured model location. Review only."
        // A selected folder can also sit inside a catalog item or another scan root.
        // Reserve each matched subtree, including ones with no measurable files.
        // A direct model override may point at a shared drive or a project.
        // Reserve measured stores, leaving neighboring tools visible for review.
        let modelRoots = Set(directModelTools.keys.map { $0.lowercased() })
        var covered = foldersOnly ? [] : known.union(customRoots).subtracting(modelRoots)
        if !foldersOnly {
            for item in report.items where item.path.contains("/workspaceStorage/") ||
                (item.kind == .models && !directModelTools.isEmpty) {
                covered.insert(Self.physicalPath(item.path).lowercased())
            }
        }
        // Preserve distinct spellings only on volumes that confirm case sensitivity.
        // Unknown volumes retain the conservative alias and known-root exclusions.
        var caseSensitive: [dev_t: Bool] = [:]
        var exactMatches = Set<String>()
        func caseSensitiveNames(in folder: Entry) -> Bool {
            let device = folder.info.st_dev
            if let known = caseSensitive[device] { return known }
            let sensitive = folder.hasCaseSensitiveNames
            caseSensitive[device] = sensitive
            return sensitive
        }
        // Configuration may use different capitalization. Check the selected
        // volume's naming rules without opening an unselected spelling.
        func catalogPath(_ physical: String, key: String, in folder: Entry) -> String {
            guard let spelling = spellings[key], spelling != physical, !caseSensitiveNames(in: folder) else {
                return physical
            }
            return spelling
        }
        func reserve(_ entry: Entry, in folder: Entry) {
            guard !added.isEmpty else { return }
            let physical = Self.physicalPath(entry.path)
            if caseSensitiveNames(in: folder) {
                exactMatches.insert(physical)
            } else {
                covered.insert(physical.lowercased())
            }
        }
        func alreadyCovered(_ path: String, explicitlyAdded: Bool) -> Bool {
            // Walk only this root's ancestors, regardless of how many matches
            // have already been measured under other roots.
            var ancestor = path[...]
            while !ancestor.isEmpty {
                let key = ancestor.lowercased()
                // A configured home only scans catalog paths. An explicit
                // request can still discover unmeasured projects inside it.
                if !foldersOnly && explicitlyAdded && customRoots.contains(key) { break }
                if covered.contains(key) || exactMatches.contains(String(ancestor)) { return true }
                guard let slash = ancestor.lastIndex(of: "/") else { break }
                ancestor = ancestor[..<slash]
            }
            return false
        }
        // A person can select a single task or transcript folder on a backup
        // drive. Match complete catalog suffixes in the supplied path without
        // opening a parent directory or inspecting the other projects there.
        func addedMatch(_ root: Entry) -> (rule: AIRule, storeRoot: String?, project: String?)? {
            let path = Self.physicalPath(root.path)
            // A selected path in agent configuration can itself resemble a
            // different tool's cache. Retain the agent's narrow store list.
            let components = root.path.split(separator: "/")
            for part in components.dropLast() where part.lowercased() == Self.agentFolder {
                let base = String(root.path[..<part.endIndex])
                let physical = Self.physicalPath(base)
                let key = catalogPath(physical, key: physical.lowercased(), in: root)
                if base.hasSuffix("/" + AIRule.openClawRoot) || catalog[key].map(Self.isAgentRoot) == true {
                    return (Self.openClaw, base, nil)
                }
            }
            let location = catalogPath(path, key: path.lowercased(), in: root)
            if let rule = catalog[location] ?? root.matchingRule(in: byName[root.name] ?? []) {
                return rule.layout == .file ? nil : (rule, nil, nil)
            }
            let parent = (root.path as NSString).deletingLastPathComponent
            var ancestor = parent
            while !ancestor.isEmpty && ancestor != "/" {
                let physical = Self.physicalPath(ancestor)
                let location = catalogPath(physical, key: physical.lowercased(), in: root)
                if let tools = directModelTools[location] {
                    guard ancestor == parent, let store = Entry.modelStore(named: root.name, in: tools) else { return nil }
                    return (store, nil, nil)
                }
                if customRoots.contains(physical.lowercased()) { break }
                let name = (ancestor as NSString).lastPathComponent
                if let rule = catalog[location] ?? byName[name]?.first(where: { ancestor.hasSuffix("/" + $0.relativePath) }) {
                    let directory = AIRule(rule.tool, rule.kind, rule.relativePath, .directory, reviewOnly: true)
                    if rule.layout == .files {
                        guard rule.tool == "Claude Code" else { return (rule, ancestor, nil) }
                        let parts = root.path.dropFirst(ancestor.count + 1).split(separator: "/")
                        let project = parts.first.map(String.init)
                        if parts.count >= 3, UUID(uuidString: String(parts[1])) != nil, parts[2] == "tool-results" {
                            return (directory, nil, project)
                        }
                        return (rule, ancestor, project)
                    }
                    guard ancestor == parent, rule.layout == .children, rule.relativePath != "apptec-agent"
                    else { return nil }
                    return (directory, nil, nil)
                }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            return nil
        }
        var scannedRoots = Set<Entry.Identity>()
        let requested = Set(added.map { Self.physicalPath($0).lowercased() })
        var skipped = 0
        var visited = 0
        let ordered = added.sorted { Self.physicalPath($0).count < Self.physicalPath($1).count }
        for path in roots + ordered {
            if Task.isCancelled { return }
            let key = Self.physicalPath(path).lowercased()
            let extra = requested.contains(key)
            let modelRoot = modelRoots.contains(key)
            if (foldersOnly || !modelRoot) && alreadyCovered(Self.physicalPath(path), explicitlyAdded: extra) {
                report.coverage.append(AICoverage(path: path, state: .excluded, detail: "Covered by another location"))
                continue
            }
            let root: Entry
            do {
                root = try Entry.read(path)
                guard root.isDirectory else { throw POSIXError(.ENOTDIR) }
                guard root.isOwned || root.info.st_uid == 0 else { throw POSIXError(.EACCES) }
                guard scannedRoots.insert(root.identity).inserted else {
                    report.coverage.append(AICoverage(path: path, state: .excluded, detail: "Covered by another location"))
                    continue
                }
                if extra, !modelRoot, !customRoots.contains(key), let match = addedMatch(root) {
                    guard root.isOwned else { throw POSIXError(.EACCES) }
                    let before = report.warnings.count
                    let rule = match.rule
                    try collect(root, rule: rule, only: nil, protection: addedReason, project: match.project,
                                discovery: "Added location · \(rule.relativePath)", added: added,
                                foldersOnly: foldersOnly, storeRoot: match.storeRoot, into: &report)
                    reserve(root, in: root)
                    report.coverage.append(AICoverage(path: path, state: before < report.warnings.count ? .limited : .checked,
                                                      detail: "Added \(rule.tool) location"))
                    continue
                }
            } catch is CancellationError {
                return
            } catch {
                report.coverage.append(AICoverage(path: path, state: Self.failureState(error),
                                                  detail: error.localizedDescription))
                skipped += 1
                continue
            }
            let before = (visited: visited, skipped: skipped, warnings: report.warnings.count)
            var excludedFolders = 0
            var devices: Set<dev_t> = [root.info.st_dev]
            // macOS exposes the writable Data volume through firmlinks under /.
            if path == "/", let data = VolumeAttributes.deviceID(ofPath: "/System/Volumes/Data") {
                devices.insert(data)
            }
            let initialRisk = extra ? addedReason : modelRoot ? modelReason : nil
            var pending: [(Entry, String?, String?)] = [(root, initialRisk, nil)]
            var parents: [Entry] = []
            while let (folder, inherited, inheritedProject) = pending.popLast() {
                if Task.isCancelled { return }
                visited += 1
                if visited.isMultiple(of: 2_000) { progress?(visited) }
                do {
                    // Keep sibling markers visible in case a home or paired workspace now surrounds the selection.
                    let entries = try folder.children(only: selected, skipRepositories: selected != nil,
                                                      searchingFor: files, including: markers) { error in
                        if selected != nil { throw error }
                        skipped += 1
                    }
                    if selected != nil { parents.append(folder) }
                    let git = entries.contains { $0.name.lowercased() == ".git" }
                    let marker = instructionProject(in: folder, entries: entries, devices: devices)
                    let project = git ? folder.name : marker ?? inheritedProject
                    let risk = inherited ?? (git ? "Inside a Git repository or worktree" :
                        marker != nil ? "Inside an AI project" : nil)
                    let folderPath = Self.physicalPath(folder.path)
                    let temporary = temporaryRoots.contains(folderPath)
                    let modelTools = foldersOnly && !directModelTools.isEmpty
                        ? directModelTools[catalogPath(folderPath, key: folderPath.lowercased(), in: folder)] : nil
                    let codex = entries.contains { $0.isFile && codexStores.contains($0.name) } &&
                        entries.contains { $0.isDirectory && ($0.name == "sessions" || $0.name == "archived_sessions") }
                    let claude = entries.contains { $0.isFile && $0.name == "history.jsonl" } &&
                        entries.contains { $0.isDirectory && $0.name == "projects" } &&
                        entries.contains { $0.isDirectory && $0.name == "file-history" }
                    for entry in entries {
                        try Task.checkCancellation()
                        if let selected, selected != entry.path && !selected.hasPrefix(entry.path + "/") { continue }
                        let physical = Self.physicalPath(entry.path)
                        guard devices.contains(entry.info.st_dev), entry.isDirectory || entry.isFile,
                              !excluded.contains(entry.path), !Self.ignored.contains(entry.name.lowercased()) else {
                            if entry.isDirectory { excludedFolders += 1 }
                            continue
                        }
                        let key = physical.lowercased()
                        if covered.contains(key) || exactMatches.contains(physical) { continue }
                        guard entry.isOwned || entry.info.st_uid == 0 else {
                            if entry.isDirectory { skipped += 1 }
                            continue
                        }

                        let addedRoot = requested.contains(key)
                        if addedRoot, !scannedRoots.insert(entry.identity).inserted { continue }
                        if modelRoots.contains(key), entry.isDirectory {
                            pending.append((entry, modelReason, project))
                            continue
                        }
                        if foldersOnly, customRoots.contains(key), entry.isDirectory {
                            pending.append((entry, addedReason, project))
                            continue
                        }
                        let configured = foldersOnly ? catalog[catalogPath(physical, key: key, in: folder)] : nil
                        let exact = configured.flatMap { ($0.layout == .file) == entry.isFile ? $0 : nil }
                        let store = entry.isDirectory ? modelTools.flatMap { Entry.modelStore(named: entry.name, in: $0) } : nil
                        let candidates = byName[entry.name] ?? []
                        if marker != nil, entry.isDirectory, entry.isOwned,
                           let cache = AIRule.projectCaches.first(where: { $0.rule.relativePath == entry.name }),
                           let manifest = try? Entry.read(folder.path + "/" + cache.manifest), manifest.isFile,
                           manifest.info.st_dev == entry.info.st_dev {
                            reserve(entry, in: folder)
                            try collect(entry, rule: cache.rule, only: selected, parents: parents,
                                        protection: "Project cache. Other development tools may use it.",
                                        project: project, discovery: "AI project marker and \(cache.manifest)",
                                        foldersOnly: foldersOnly, into: &report)
                        } else if let rule = store ?? exact ?? entry.matchingRule(in: candidates) {
                            guard entry.isOwned else { continue }
                            var reason = risk ?? (addedRoot ? addedReason : nil)
                            if reason == nil {
                                let base = String(entry.path.dropLast(rule.relativePath.count + 1))
                                if base.isEmpty || (try? Entry.read(base).isOwned) != true {
                                    reason = "Outside a user-owned location"
                                }
                            }
                            reserve(entry, in: folder)
                            try collect(entry, rule: rule, only: selected, parents: parents,
                                        protection: reason, project: project,
                                        discovery: "Matched \(rule.tool) layout · \(rule.relativePath)",
                                        added: added, deep: !roots.isEmpty, foldersOnly: foldersOnly, into: &report)
                        } else if selected == nil, entry.isFile, entry.isOwned,
                                  let model = AIRule.standaloneModel(named: entry.name) {
                            reserve(entry, in: folder)
                            try collectModel(entry, rule: model, project: project, into: &report)
                        } else if let rule = candidates.first(where: {
                            guard ($0.layout == .file) == entry.isFile else { return false }
                            return ($0.recognizesLooseDatabase && entry.isFile) ||
                                (codex && $0.relativePath == ".codex/" + entry.name) ||
                                (claude && $0.relativePath == ".claude/" + entry.name)
                        }) ?? entry.possibleArtifact(in: folder, siblings: entries, temporary: temporary) {
                            if selected == nil && entry.isOwned {
                                reserve(entry, in: folder)
                                let workspace = entry.name == "scratch" ? entries.first { $0.name == "worktrees" } : nil
                                let hint = workspace?.singleProject(on: entry.info.st_dev)
                                let detail = workspace != nil ? "Paired scratch and worktrees folders" :
                                    codex || claude ? "Recognized \(rule.tool) home · \(entry.name)" :
                                    "Possible \(rule.tool) artifact · \(entry.name)"
                                try collect(entry, rule: rule, only: nil,
                                            protection: "Possible AI artifact. Review its location manually.",
                                            project: hint ?? project, discovery: detail,
                                            added: added, deep: !roots.isEmpty, foldersOnly: foldersOnly, into: &report)
                            }
                        } else if entry.isDirectory {
                            let reason = risk ?? (addedRoot ? addedReason :
                                entry.name.hasSuffix(".app") ? "Inside an application" : nil)
                            pending.append((entry, reason, project))
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    skipped += 1
                    if folder.path == path || skipped - before.skipped <= 10 {
                        report.coverage.append(AICoverage(path: folder.path, state: Self.failureState(error),
                                                          detail: error.localizedDescription))
                    }
                }
            }
            let partial = skipped > before.skipped || report.warnings.count > before.warnings
            report.coverage.append(AICoverage(path: path, state: partial ? .limited : .checked,
                detail: "\(visited - before.visited) folders visited · \(excludedFolders) excluded · \(skipped - before.skipped) inaccessible"))
        }
        if skipped > 0 { report.warnings.append("Could not fully inspect \(skipped) folders or entries.") }
    }

    struct Entry {
        struct Identity: Hashable {
            let device: dev_t
            let inode: ino_t
        }

        let path: String
        let name: String
        let info: stat

        var identity: Identity { Identity(device: info.st_dev, inode: info.st_ino) }
        var isDirectory: Bool { info.st_mode & S_IFMT == S_IFDIR }
        var isFile: Bool { info.st_mode & S_IFMT == S_IFREG }
        var isOwned: Bool { info.st_uid == getuid() }

        fileprivate var hasCaseSensitiveNames: Bool {
            let fd = open(physicalPath(path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var current = stat()
            guard fstat(fd, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino else { return false }
            return fpathconf(fd, _PC_CASE_SENSITIVE) == 1
        }

        static func modelStore(named name: String, in tools: Set<String>) -> AIRule? {
            // If both variables point at one folder, attribute blobs once.
            if tools.contains("Ollama"), name == "blobs" || name == "manifests" {
                return AIRule("Ollama", .models, name, .directory, reviewOnly: true)
            }
            let repository = ["models--", "datasets--", "spaces--", "kernels--"].contains {
                name.hasPrefix($0) && name.count > $0.count
            }
            guard tools.contains("Hugging Face"), repository || name == "blobs" || name == ".locks" else { return nil }
            return AIRule("Hugging Face", .models, name, .directory, reviewOnly: true)
        }

        private static let editorStorage = AIRule.macEditorStorage +
            AIRule.linuxEditorStorage.filter { !AIRule.macEditorStorage.contains($0) }

        var editorChatRule: AIRule? {
            // Avoid splitting every ordinary directory path during a deep scan.
            guard isDirectory, AIRule.editorChatFolders.contains(name) || AIRule.copilotChatFolders[name] != nil
            else { return nil }
            return AIRule.editorChatRule(at: path, storage: Self.editorStorage)
        }

        func matchingRule(in candidates: [AIRule]) -> AIRule? {
            if isDirectory, name.hasPrefix(".aider.tags.cache.v"), UInt(name.dropFirst(".aider.tags.cache.v".count)) != nil {
                return AIRule("Aider", .caches, name, .directory, reviewOnly: true)
            }
            return editorChatRule ?? candidates.first {
                path.hasSuffix("/" + $0.relativePath) && ($0.layout == .file) == isFile
            }
        }

        func singleProject(on device: dev_t) -> String? {
            guard isDirectory, isOwned, info.st_dev == device, let contents = try? children() else { return nil }
            let projects = contents.filter { $0.isDirectory && !$0.name.hasPrefix(".") }
            guard projects.count == 1, projects[0].isOwned, projects[0].info.st_dev == device else { return nil }
            return projects[0].name
        }

        // Finder launches do not inherit tool-specific shell variables. Recognize
        // tool-home markers even when a temporary directory has lost its override.
        private static let sensitiveNames: Set<String> = [
            "auth.json", ".credentials.json", "credentials.json", ".claude.json",
            "config.toml", "settings.json", ".env", ".ssh", ".gnupg", ".aws",
        ]
        private static let protectedStoreNames = Set(AIRule.protectedStoreNames.map { $0.lowercased() })
        private static let instructionLeaves = Dictionary(grouping: MacAIService.instructions) {
            ($0 as NSString).lastPathComponent
        }
        private static let protectedDirectories = (AIRule.protectedDirectoryPaths + [
            ".cache/huggingface/hub/blobs", ".cache/huggingface/hub/.locks"
        ] +
            (AIRule.macRules + AIRule.linuxRules + editorStorage)
            .filter { $0.reviewOnly && $0.layout != .file }
            .map(\.relativePath)).map { "/" + $0.lowercased() + "/" }
        private static let protectedDirectoryNames = Set(protectedDirectories.map { ($0 as NSString).lastPathComponent })
            .union(["tool-results", "projects"])

        fileprivate var insideProtectedDirectory: Bool {
            let location = path.lowercased() + (isDirectory ? "/" : "")
            if location.contains("/tool-results/") && location.contains("/.claude/projects/") { return true }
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
                      matching include: ((String, UInt8) -> Bool)? = nil,
                      searchingFor files: Set<String>? = nil, including markers: Set<String> = [],
                      limit: Int? = nil,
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
            let selectedName = selected.map { target -> Substring in
                let prefix = path == "/" ? "/" : path + "/"
                guard target.hasPrefix(prefix) else { return "" }
                return target.dropFirst(prefix.count).prefix { $0 != "/" }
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
                if skipRepositories && name.hasPrefix(".") && name.lowercased() == ".git" { throw Skip.repository }
                if let selectedName, selectedName != name, !markers.contains(name) { continue }
                if let include, !include(name, record.pointee.d_type) { continue }
                if let files, record.pointee.d_type != DT_UNKNOWN, record.pointee.d_type != DT_DIR,
                   !files.contains(name), !name.hasPrefix("rollout-"),
                   !(name.hasPrefix(".") && name.lowercased() == ".git") {
                    // Skip unrelated siblings before stat. Name-only discoveries
                    // never participate in cleanup revalidation.
                    guard selected == nil, record.pointee.d_type == DT_REG,
                          AIRule.standaloneModel(named: name) != nil else { continue }
                }
                if let limit, entries.count >= limit { throw POSIXError(.EFBIG) }
                let child = path == "/" ? "/" + name : path + "/" + name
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
                  protectedParent: Bool? = nil, foldersOnly: Bool = false,
                  onExcludedHome: (Entry) -> Void = { _ in },
                  entryLimit: Int? = nil,
                  observe: (Entry) throws -> Void = { _ in },
                  onIncomplete: () -> Void) throws -> AIItem {
            // Budget the root and all queued entries, including siblings.
            // A single wide folder must not be read in full before the limit.
            if let entryLimit, entryLimit < 1 { throw POSIXError(.EFBIG) }
            var remaining = entryLimit.map { $0 - 1 }
            var bytes: Int64 = 0
            var latest = Date.distantPast
            var hash = Hasher()
            var protection = initial ?? (rule.reviewOnly ? "Review only. May contain personal or app data." : nil)
            var incomplete = false
            var links: [String: Int64] = [:]
            var projects = Set<String>()
            var pending = [self]
            var verification: [Entry] = []
            while let entry = pending.popLast() {
                try Task.checkCancellation()
                if foldersOnly && MacAIService.ignored.contains(entry.name.lowercased()) { continue }
                if !homes.isEmpty && homes.contains(physicalPath(entry.path).lowercased()) {
                    if entry.isDirectory, entry.isOwned, entry.info.st_dev == info.st_dev { onExcludedHome(entry) }
                    continue
                }
                let s = entry.info
                guard s.st_dev == info.st_dev, entry.isOwned else {
                    incomplete = true
                    protection = "Contains a mount or another user's files"
                    continue
                }
                try observe(entry)
                let name = entry.name.lowercased()
                if name == ".git" || (rule.relativePath == "apptec-agent" && name == "worktrees") {
                    protection = "Contains a Git repository or worktree"
                }
                let instruction = Self.instructionLeaves[entry.name]?.first {
                    (entry.isDirectory || AIRule.projectInstructionFiles.contains($0)) && entry.path.hasSuffix("/" + $0)
                }
                if name == ".git" || AIRule.projectMarkers.contains(entry.name) || instruction != nil {
                    let folder = String(entry.path.dropLast((instruction ?? entry.name).count + 1))
                    projects.insert((folder as NSString).lastPathComponent)
                    if protection == nil { protection = "Contains an AI project" }
                }
                if Self.sensitiveNames.contains(name) {
                    protection = "Contains possible credentials or configuration"
                }
                if protection == nil, rule.kind != .models, entry.isFile,
                   AIRule.standaloneModel(named: entry.name) != nil {
                    protection = "Contains a possible model file"
                }
                if protection == nil {
                    // The root can be inside a protected location. Below it every
                    // parent was checked, so only a new matching directory matters.
                    let checkPath = isFile || (entry.isDirectory &&
                        (entry.path == path || Self.protectedDirectoryNames.contains(name)))
                    if (entry.isFile && Self.protectedStoreNames.contains(name)) ||
                        (checkPath && (protectedParent ?? entry.insideProtectedDirectory)) {
                        protection = "Contains read-only app or recovery data"
                    }
                }

                if !foldersOnly {
                    // Include inode and nanosecond change time to detect same-size edits and replacements.
                    hash.combine(entry.path)
                    hash.combine(s.st_dev)
                    hash.combine(s.st_ino)
                    hash.combine(s.st_ctimespec.tv_sec)
                    hash.combine(s.st_ctimespec.tv_nsec)
                    hash.combine(s.st_mtimespec.tv_sec)
                    hash.combine(s.st_mtimespec.tv_nsec)
                    hash.combine(s.st_size)
                }
                let time = Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9
                latest = max(latest, Date(timeIntervalSince1970: time))
                if revalidating && (entry.isFile || entry.isDirectory) { verification.append(entry) }
                if entry.isDirectory {
                    do {
                        var children = try entry.children(limit: remaining) { error in
                            if revalidating { throw error }
                            incomplete = true
                            protection = "Some contents could not be checked"
                        }
                        if let available = remaining { remaining = available - children.count }
                        // Stable order is needed for removal fingerprints only.
                        if !foldersOnly {
                            var comparisons = 0
                            try children.sort {
                                comparisons += 1
                                if comparisons.isMultiple(of: 4096) { try Task.checkCancellation() }
                                return $0.name < $1.name
                            }
                        }
                        if pending.isEmpty { pending = children } else { pending += children }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch POSIXError.EFBIG where entryLimit != nil {
                        throw POSIXError(.EFBIG)
                    } catch {
                        incomplete = true
                        protection = "Some contents could not be checked"
                    }
                } else if entry.isFile {
                    let size = s.st_blocks * 512
                    if s.st_nlink > 1 {
                        let key = "\(AITarget.mac.id):\(s.st_dev):\(s.st_ino)"
                        guard links[key] == nil else { continue }
                        links[key] = size
                    }
                    bytes += size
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
            let standalone = rule.kind == .models && rule.layout == .file && AIRule.standaloneModel(named: name) == rule
            return AIItem(
                target: .mac, tool: rule.tool, kind: rule.kind, path: path,
                bytes: bytes, modified: latest, fingerprint: foldersOnly || standalone ? "" : String(hash.finalize()),
                protection: protection,
                project: projects.count == 1 ? projects.first : nil, linkedBytes: links
            )
        }
    }
}
