import CryptoKit
import Foundation

struct DockerAIService: Sendable {
    private let executable: URL
    private let timeout: Duration
    private let inventoryLimit: Int
    private static let numberedWorkspaces = AIRule.temporaryRules.map {
        AIRule($0.tool, .scratch, $0.relativePath, .directory, reviewOnly: true)
    }
    private static let agentScratch = AIRule("AI Agent", .scratch, "scratch", .directory, reviewOnly: true)
    private static let homeRules = AIRule.homeRules + AIRule.linuxRules + AIRule.projectRules
    private static let modelRoots = homeRules.filter { $0.kind == .models }.map(\.relativePath).joined(separator: ":")
    private static let rules = homeRules + AIRule.temporaryRules + numberedWorkspaces + [agentScratch]
        + AIRule.projectCaches.map(\.rule)
    private static let protectedDirectories = AIRule.protectedDirectoryPaths + AIRule.linuxEditorStorage.map(\.relativePath)
        + AIRule.linuxRules.filter { $0.reviewOnly && $0.layout != .file }.map(\.relativePath)
        + [".cache/huggingface/hub/blobs", ".cache/huggingface/hub/.locks"]
    private static let instructionFiles = AIRule.projectMarkers.sorted() + AIRule.projectInstructionFiles
    // A trailing slash distinguishes directory markers from files such as .clinerules.
    private static let projectInstructions = instructionFiles + AIRule.projectInstructionDirectories.map { $0 + "/" }
    private static let storeMarkers = (AIRule.protectedStoreNames + protectedDirectories.map { $0 + "/" } + instructionFiles
        + [".claude/projects/*/tool-results/"]).joined(separator: ":")
    private static let projectMarkers = Set((homeRules + AIRule.linuxEditorStorage).map { String($0.relativePath.prefix { $0 != "/" }) })
        .union(["scratch", String(AIRule.openClawRoot.prefix { $0 != "/" })]).sorted().joined(separator: ":")
    private static let projectExclusions = Set(projectInstructions.map { String($0.prefix { $0 != "/" }) })
        .union(AIRule.projectCaches.map { $0.rule.relativePath }).sorted().joined(separator: ":")
    private static let cacheManifests = Set(AIRule.projectCaches.map(\.manifest)).sorted().joined(separator: ":")
    private static let agentStores = AIRule.openClawStores.map {
        $0.relativePath + ($0.layout == .directory ? "/" : "")
    }.joined(separator: ":")
    private static let agentDirectory = (AIRule.openClawRoot as NSString).lastPathComponent
    private static let looseDatabases = AIRule.homeRules.filter(\.recognizesLooseDatabase)
    private static let databaseMarkers = looseDatabases.map {
        ($0.relativePath as NSString).lastPathComponent
    }.joined(separator: ":")
    private static let codexDatabases = looseDatabases.filter {
        $0.relativePath.hasPrefix(".codex/")
    }.map { ($0.relativePath as NSString).lastPathComponent }.joined(separator: ":")

    private static func directoryNames(in prefix: String) -> String {
        homeRules.filter { $0.layout != .file && $0.relativePath.hasPrefix(prefix + "/") }
            .map { String($0.relativePath.dropFirst(prefix.count + 1).prefix { $0 != "/" }) }.joined(separator: ":")
    }

    init(executable: URL? = nil, timeout: Duration = .seconds(60), inventoryLimit: Int = 32 * 1024 * 1024) {
        let paths = [
            "/usr/local/bin/docker", "/opt/homebrew/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
            NSHomeDirectory() + "/.docker/bin/docker",
        ]
        self.executable = executable ?? URL(fileURLWithPath:
            paths.first(where: FileManager.default.isExecutableFile) ?? paths[0])
        self.timeout = timeout
        self.inventoryLimit = inventoryLimit
    }

    func containers() async throws -> [AITarget] {
        let host = try await localHost()
        let data = try await run(["--host", host, "ps", "--no-trunc", "--format",
                                  "[{{json .ID}},{{json .Names}},{{json .Image}}]"])
        return try data.split(separator: 10).map {
            guard let row = try? JSONDecoder().decode([String].self, from: $0),
                  row.count == 3, Self.validID(row[0]), !row[1].isEmpty else { throw Failure.invalid }
            return AITarget(id: row[0], name: row[1], image: row[2])
        }
    }

    func scan(_ target: AITarget, deep: Bool = false) async -> AIReport {
        var inventory = Inventory(report: AIReport(target: target), deep: deep)
        do {
            guard Self.validID(target.id) else { throw Failure.invalid }
            let host = try await localHost()
            let inspection = try await inspect(target, host: host)
            for mount in inspection.mounts { inventory.note(mount.path, mount.state, mount.detail) }
            let arguments = Self.arguments(target, host: host, inspection: inspection, deep: deep)
            try await run(arguments, limit: inventoryLimit) { chunk in
                try inventory.consume(chunk, host: host)
            }
            guard inventory.ended, inventory.workspace == nil else { throw Failure.invalid }
        } catch {
            inventory.interrupt(error)
        }
        return inventory.report
    }

    func remove(_ item: AIItem) async throws {
        guard item.blockedReason == nil, Self.validPath(item.path), !Self.insideProtectedDirectory(item.path),
              Self.rules.contains(where: { !$0.reviewOnly && $0.tool == item.tool && $0.kind == item.kind }),
              item.fingerprint.utf8.count == 64 else { throw Failure.changed }
        guard Self.validID(item.target.id) else { throw Failure.invalid }
        let host = try await localHost()
        let inspection = try await inspect(item.target, host: host)
        do {
            let result = try await run(Self.arguments(item.target, host: host, inspection: inspection, item: item))
            guard result == Data("removed\n".utf8) else { throw Failure.unknown }
        } catch Failure.timeout {
            throw Failure.unknown
        }
    }

    private static func validID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // A recursive transcript scan reports individual files without their ancestors' metadata.
    private static func insideProtectedDirectory(_ path: String) -> Bool {
        if let projects = path.range(of: "/.claude/projects/"),
           path[projects.upperBound...].contains("/tool-results/") { return true }
        return protectedDirectories.contains { path.contains("/\($0)/") }
    }

    private static func validPath(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.utf8.contains(0) &&
            value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".git" }
    }

    // Resolve the endpoint again for each operation. The socket, full container ID and
    // exact path bytes are part of the fingerprint, so context/name reuse fails closed.
    private func localHost() async throws -> String {
        let data = try await run(["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"])
        guard let host = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
              host.hasPrefix("unix:///"), !host.contains("\n"), !host.utf8.contains(0)
        else { throw Failure.remote }
        return host
    }

    private struct Inspection {
        let workingDirectory: String
        var mounts: [AICoverage] = []

        // Pass one argument. Escape the delimiter and literal backslashes in
        // the same octal form used by Linux mountinfo.
        var excludedPaths: String {
            mounts.map {
                $0.path.replacingOccurrences(of: "\\", with: "\\134")
                    .replacingOccurrences(of: ":", with: "\\072") + ":"
            }.joined()
        }
    }

    // Request only container paths and volume identifiers. A bind's source
    // can reveal host paths and is never needed for inventory or cleanup.
    private func inspect(_ target: AITarget, host: String) async throws -> Inspection {
        let format = #"{{json .Config.WorkingDir}}{{println}}{{range .Mounts}}"# +
            #"[{{json .Type}},{{json .Destination}},{{if and (eq .Type "volume") .Name}}{{json .Name}}{{else}}""{{end}}]{{println}}{{end}}"# +
            #"{{range $path, $_ := .HostConfig.Tmpfs}}["tmpfs",{{json $path}},""]{{println}}{{end}}"#
        let data = try await run(["--host", host, "inspect", "--type", "container", "--format", format, target.id])
        let decoder = JSONDecoder()
        var rows = data.split(separator: 10).makeIterator()
        guard let first = rows.next(), let directory = try? decoder.decode(String.self, from: first)
        else { throw Failure.invalid }
        let work = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        var inspection = Inspection(workingDirectory: Self.validPath(work) ? work : "")
        var destinations = Set<Data>()
        while let row = rows.next() {
            guard let fields = try? decoder.decode([String].self, from: row), fields.count == 3,
                  fields[1].hasPrefix("/"), !fields[1].utf8.contains(0) else { throw Failure.invalid }
            guard destinations.insert(Data(fields[1].utf8)).inserted else { continue }
            let detail = switch fields[0] {
            case "bind": "Bind mount. Host files excluded."
            case "volume": fields[2].isEmpty ? "Docker volume excluded." : "Docker volume \(fields[2]) excluded."
            case "tmpfs": "Temporary filesystem excluded."
            default: "Mounted storage excluded."
            }
            inspection.mounts.append(AICoverage(path: fields[1], state: .excluded, detail: detail))
        }
        return inspection
    }

    private static func arguments(_ target: AITarget, host: String, inspection: Inspection,
                                  item: AIItem? = nil, deep: Bool = false) -> [String] {
        let markers = projectMarkers + (deep ? ":" + databaseMarkers : "")
        var args = ["--host", host, "exec", target.id, "/bin/sh", "-c", Self.script, "opendisk",
                    host, target.id, item?.path ?? "", item?.fingerprint ?? "", Self.storeMarkers,
                    inspection.excludedPaths, inspection.workingDirectory, markers,
                    Self.projectInstructions.joined(separator: ":"), deep ? "deep" : "quick",
                    AIRule.editorChatFolders.joined(separator: ":"),
                    AIRule.copilotChatFolders.keys.sorted().joined(separator: ":"), Self.modelRoots,
                    Self.codexDatabases, directoryNames(in: ".codex"), directoryNames(in: ".claude"),
                    directoryNames(in: ".cache/huggingface"), agentStores,
                    directoryNames(in: ".copilot"), directoryNames(in: ".cache/vllm"), agentDirectory,
                    projectExclusions, cacheManifests]
        for (index, rule) in Self.rules.enumerated() {
            if item != nil && rule.reviewOnly { continue }
            let scope: String
            if Self.numberedWorkspaces.contains(rule) { scope = "uid" }
            else if rule == Self.agentScratch { scope = "scratch" }
            else if let cache = AIRule.projectCaches.first(where: { $0.rule == rule }) { scope = "build:" + cache.manifest }
            else { scope = index < homeRules.count ? "home" : "tmp" }
            args += [String(index), scope, rule.relativePath, rule.layout.rawValue]
            // Keep the original index for attribution. Only deep project scans
            // receive the additional read-only matches for relocated data.
            if item == nil && deep && scope == "home" {
                if rule.recognizesLooseDatabase {
                    args += ["r\(index)", "database", (rule.relativePath as NSString).lastPathComponent, "file"]
                } else if rule.relativePath.hasPrefix(".codex/") || rule.relativePath.hasPrefix(".claude/") {
                    args += ["r\(index)", "profile", rule.relativePath, rule.layout.rawValue]
                }
            }
        }
        if item == nil {
            // Search roots never receive a numeric removal rule.
            for root in AIRule.linuxEditorStorage {
                args += ["editor", "home", root.relativePath, "editor"]
            }
            args += ["openclaw", "home", AIRule.openClawRoot, "openclaw"]
        }
        return args
    }

    private func run(_ arguments: [String]) async throws -> Data {
        var output = Data()
        try await run(arguments, limit: 32 * 1024 * 1024) { output.append($0) }
        return output
    }

    // The CLI may stall on a stopped daemon. Drain the pipe without a blocking read,
    // bound memory, and stop the child on timeout, task cancellation or output overflow.
    private func run(_ arguments: [String], limit: Int, consume: (Data) throws -> Void) async throws {
        try Task.checkCancellation()
        let process = Process(), pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        // Only stdout carries protocol data. Exit codes provide sanitized failures.
        process.standardError = FileHandle.nullDevice
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw Failure.unavailable }
        do { try process.run() } catch { throw Failure.unavailable }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? pipe.fileHandleForReading.close()
        }
        let deadline = ContinuousClock.now + timeout
        var remaining = max(0, limit), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                try consume(Data(buffer.prefix(min(count, remaining))))
                guard count <= remaining else { throw Failure.tooLarge }
                remaining -= count
                continue
            }
            guard count == 0 || errno == EAGAIN || errno == EINTR else { throw Failure.invalid }
            if count == 0 && !process.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        switch process.terminationStatus {
        case 0: return
        case 42: throw Failure.changed
        case 43: throw Failure.removal
        case 44, 126, 127: throw Failure.unsupported
        default:
            if arguments.count > 2 && ["exec", "inspect"].contains(arguments[2]) { throw Failure.container }
            throw Failure.unavailable
        }
    }

    private enum Failure: String, LocalizedError {
        case unavailable = "Docker CLI or daemon unavailable. Check that Docker is installed and running."
        case remote = "Only local Docker Unix sockets are supported."
        case container = "Cannot access this container. Check that it is running and permits shell commands."
        case unsupported = "Requires a Linux shell, mount information and standard file utilities."
        case timeout = "Docker timed out. Rescan before retrying."
        case tooLarge = "Container inventory exceeded the output limit."
        case invalid = "Incomplete or unexpected Docker response."
        case changed = "Item changed or is protected. Rescan before removing it."
        case removal = "Docker removal failed. Check permissions and rescan for partial changes."
        case unknown = "Removal outcome unknown. Docker may still be working. Verify the container before retrying."

        var errorDescription: String? { rawValue }
    }

    // Read one NUL-framed batch at a time. Never pair a truncated metadata
    // field with its paths or lose earlier batches when the CLI stops.
    private struct Inventory {
        var report: AIReport
        let deep: Bool
        var seen: [String: Int] = [:]
        var checked = Set<Data>()
        var excluded = Set<Data>()
        var workspace: String?
        var readOnlyReason: String?
        var ended = false
        var field = Data()
        var tag: String?
        var count = 0
        var paths: [String?] = []

        mutating func interrupt(_ error: Error) {
            let detail = error is CancellationError ? "Container scan stopped." : error.localizedDescription
            report.warnings.insert(detail, at: 0)
            let limited = error is CancellationError || error as? Failure == .timeout || error as? Failure == .tooLarge
            report.coverage.append(AICoverage(path: workspace ?? report.target.name, state: limited ? .limited : .unavailable,
                                              detail: detail))
            report.protectItems(reason: "Incomplete container scan. Rescan before removing items.")
        }

        mutating func warn(_ message: String) {
            if !report.warnings.contains(message) { report.warnings.append(message) }
        }

        mutating func unsupportedName() {
            let detail = "Skipped Linux filenames that are not valid UTF-8."
            if !report.warnings.contains(detail) { note(report.target.name, .limited, detail) }
        }

        mutating func note(_ path: String, _ state: AICoverage.State, _ detail: String) {
            if state != .checked && state != .excluded { warn(detail) }
            if report.coverage.count < 512 {
                if state == .checked && !checked.insert(Data(path.utf8)).inserted { return }
                // Keep Docker's specific mount type and volume name when the walk skips it again.
                if state == .excluded && !excluded.insert(Data(path.utf8)).inserted { return }
                report.coverage.append(AICoverage(path: path, state: state, detail: detail))
            } else {
                warn("Some container coverage details were omitted.")
            }
        }

        mutating func consume(_ chunk: Data, host: String) throws {
            var bytes = chunk[...]
            while !bytes.isEmpty {
                guard !ended else { throw Failure.invalid }
                guard let end = bytes.firstIndex(of: 0) else {
                    field.append(bytes)
                    return
                }
                field.append(bytes[..<end])
                try consumeField(host: host)
                field.removeAll(keepingCapacity: true)
                bytes = bytes[(end + 1)...]
            }
        }

        mutating func consumeField(host: String) throws {
            guard let tag else {
                guard let value = String(data: field, encoding: .utf8) else { throw Failure.invalid }
                switch value {
                case "end": ended = true
                case "readonly":
                    guard readOnlyReason == nil, report.items.isEmpty, workspace == nil else { throw Failure.invalid }
                    let detail = "Read-only inventory. This container needs sha256sum to verify removals."
                    readOnlyReason = detail
                    note("Removal requirements", .checked, detail)
                default: self.tag = value
                }
                return
            }
            if count == 0 {
                guard let text = String(data: field, encoding: .utf8) else {
                    // Linux directory names can contain arbitrary bytes. Discard only
                    // standalone coverage paths, never counts, framing or metadata.
                    guard ["checked", "models", "skip", "denied", "editor-limit", "agent-limit", "store-limit"].contains(tag)
                    else { throw Failure.invalid }
                    unsupportedName()
                    self.tag = nil
                    return
                }
                switch tag {
                case "checked": note(text, .checked, "Checked known AI storage locations.")
                case "models": note(text, .checked, "Checked named model directories.")
                case "workspace":
                    guard workspace == nil, validPath(text) else { throw Failure.invalid }
                    // A working directory may also be one or more configured homes.
                    // Its final workspace status supersedes the narrower checks.
                    if checked.remove(Data(text.utf8)) != nil {
                        report.coverage.removeAll { $0.state == .checked && $0.path.utf8.elementsEqual(text.utf8) }
                    }
                    workspace = text
                case "editor-limit":
                    // A nested chat search can end before its enclosing project walk.
                    note(text, .limited, "The editor search reached its workspace limit.")
                case "agent-limit":
                    note(text, .limited, "The OpenClaw search reached its agent limit.")
                case "store-limit":
                    note(text, .limited, "The search beside mounted storage reached its 4,096-entry limit.")
                case "quick", "deep", "limit":
                    // A missing completion must never turn a partial inventory into eligible items.
                    guard workspace?.utf8.elementsEqual(text.utf8) == true || (tag == "limit" && workspace == nil)
                    else { throw Failure.invalid }
                    workspace = nil
                    if tag == "limit" {
                        note(text, .limited, "The workspace search reached its depth, folder or model file limit.")
                    } else {
                        note(text, .checked, tag == "quick" ? "Checked this workspace and its direct project folders."
                             : "Checked this workspace and nested projects, including hidden folders.")
                    }
                case "skip": note(text, .excluded, "Skipped mounted, linked or version-controlled locations.")
                case "denied": note(text, .denied, "Some locations were inaccessible. Check container permissions.")
                default:
                    guard let size = Int(text), (1...131072).contains(size) else { throw Failure.invalid }
                    count = size
                    return
                }
                self.tag = nil
                return
            }
            if paths.count < count {
                paths.append(String(data: field, encoding: .utf8))
                return
            }
            guard let metadata = String(data: field, encoding: .utf8) else { throw Failure.invalid }
            try addBatch(tag, metadata: metadata, host: host)
            self.tag = nil
            count = 0
            paths.removeAll(keepingCapacity: true)
        }

        mutating func addBatch(_ tag: String, metadata: String, host: String) throws {
            let target = report.target
            let results = tag.hasPrefix("~")
            let directModel = tag.hasPrefix("@")
            let source = tag.dropFirst(results || directModel ? 1 : 0)
            let uncertain = source.hasPrefix("?")
            let project = source.hasPrefix("!")
            let splitStore = source.hasPrefix("^")
            let relocated = source.hasPrefix("r")
            let index = Int(source.dropFirst(uncertain || project || splitStore || relocated ? 1 : 0))
            let rule: AIRule
            var agent: (id: String, project: String?)?
            if tag == "model" {
                guard deep, count == 1, let workspace else { throw Failure.invalid }
                guard let path = paths[0] else { unsupportedName(); return }
                guard path.utf8.starts(with: (workspace + "/").utf8),
                      let file = AIRule.standaloneModel(named: String(path.split(separator: "/").last ?? ""))
                else { throw Failure.invalid }
                rule = file
            } else if tag == "editor" || tag == "openclaw" || tag == "openclaw-state" {
                guard count == 1 else { throw Failure.invalid }
                guard let path = paths[0] else { unsupportedName(); return }
                if let workspace {
                    guard tag == "openclaw" || (tag == "editor" && deep),
                          path.utf8.starts(with: (workspace + "/").utf8)
                    else { throw Failure.invalid }
                }
                if tag != "editor" {
                    let anchor = tag == "openclaw" ? AIRule.openClawRoot : agentDirectory
                    guard let root = path.range(of: "/\(anchor)/", options: .backwards)
                    else { throw Failure.invalid }
                    let parts = path[root.upperBound...].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
                    guard parts.count == 2, !parts[0].isEmpty,
                          let store = AIRule.openClawStores.first(where: { $0.reviewOnly && $0.relativePath == parts[1] })
                    else { throw Failure.invalid }
                    let owner = path[..<root.lowerBound].split(separator: "/").last.map(String.init)
                    agent = (String(parts[0]), workspace == nil ? nil : owner)
                    rule = store
                } else {
                    guard let chat = AIRule.editorChatRule(at: path, storage: AIRule.linuxEditorStorage)
                    else { throw Failure.invalid }
                    rule = chat
                }
            } else {
                guard let index, rules.indices.contains(index),
                      !splitStore || [.children, .files].contains(rules[index].layout),
                      !directModel || rules[index].kind == .models,
                      !results || rules[index].relativePath == ".claude/projects" else { throw Failure.invalid }
                rule = rules[index]
                if relocated {
                    guard deep, workspace != nil, !directModel,
                          rule.recognizesLooseDatabase || rule.relativePath.hasPrefix(".codex/") ||
                            rule.relativePath.hasPrefix(".claude/") else { throw Failure.invalid }
                }
            }
            let layout: AIRule.Layout = results ? .directory : rule.layout
            var records = metadata.split(separator: "\n")
            let incomplete = records.last == "incomplete"
            if incomplete {
                note(paths[0] ?? target.name, .denied, "Some items could not be inspected. Check container permissions.")
                // A partial file batch cannot be paired with its paths. A single
                // aggregate still has a useful lower bound on its allocated size.
                guard layout == .children || layout == .directory else { return }
                records.removeLast()
                if records.isEmpty { return }
            }
            let singleFile = tag == "model" || (agent != nil && layout == .file)
            guard metadata.hasSuffix("\n"), !records.isEmpty, !singleFile || records.count == 1,
                  layout == .files ? records.count == count : count == 1 else { throw Failure.invalid }
            var batch: [AIItem] = []
            items: for (offset, path) in paths.enumerated() {
                try Task.checkCancellation()
                guard let path else { unsupportedName(); continue }
                guard validPath(path) else {
                    warn("Skipped invalid or protected container paths.")
                    continue
                }
                if relocated, let workspace, !path.utf8.starts(with: (workspace + "/").utf8) { throw Failure.invalid }
                // The session walk also sees adjacent checkpoints in Deep
                // mode. Preserve batch offsets and keep these out of cleanup.
                var itemRule = rule
                if layout == .files, !rule.acceptsFile(path) {
                    guard deep, let weights = AIRule.standaloneModel(named: String(path.split(separator: "/").last ?? ""))
                    else { throw Failure.invalid }
                    itemRule = weights
                }
                let standalone = itemRule.tool == AIRule.standaloneModelTool
                let lines = layout == .files ? records[offset...offset] : records[...]
                var bytes: Int64 = 0, latest: Int64 = 0
                var measured = false
                var sharedFiles: [String: Int64] = [:]
                var protection = rule.reviewOnly ? "Review only. May contain work or recovery data." : readOnlyReason
                var projectName: String?
                var discovery: String?
                if standalone {
                    protection = "Review only. Possible standalone model."
                    discovery = "Deep scan · model filename and metadata only"
                    if tag == "model" { projectName = path.split(separator: "/").dropLast().last.map(String.init) }
                }
                if tag == "editor" {
                    for storage in AIRule.linuxEditorStorage {
                        if let range = path.range(of: "/\(storage.relativePath)/", options: .backwards) {
                            discovery = "\(storage.tool) workspace · \(rule.relativePath)"
                            if workspace != nil {
                                projectName = path[..<range.lowerBound].split(separator: "/").last.map(String.init)
                            }
                            break
                        }
                    }
                }
                if let agent {
                    let source = tag == "openclaw" ? "OpenClaw agent" : "Configured OpenClaw agent"
                    discovery = "\(source) \(agent.id) · \(rule.relativePath)"
                    projectName = agent.project
                }
                if project {
                    protection = "Review only. Inside a project workspace."
                    discovery = "Project workspace · \(rule.relativePath)"
                    let location = path + "/"
                    if let range = location.range(of: "/\(rule.relativePath)/", options: .backwards) {
                        projectName = location[..<range.lowerBound].split(separator: "/").last.map(String.init)
                    }
                }
                if relocated {
                    let database = rule.recognizesLooseDatabase
                    let name = (rule.relativePath as NSString).lastPathComponent
                    protection = "Review only. Possible copy of \(rule.tool) data."
                    discovery = database ? "Deep scan · database filename" : "Recognized \(rule.tool) home · \(name)"
                    if rule.layout == .files {
                        if let range = path.range(of: "/\(name)/", options: .backwards) {
                            projectName = path[..<range.lowerBound].split(separator: "/").last.map(String.init)
                        }
                    } else {
                        projectName = path.split(separator: "/").dropLast(rule.layout == .children ? 2 : 1).last.map(String.init)
                    }
                }
                if uncertain { protection = "Review only. Custom path could contain unrelated work." }
                if splitStore { protection = "Review only. Other parts of this location are mounted." }
                if directModel {
                    protection = "Review only. Configured model store."
                    discovery = "Configured \(rule.tool) store · \(path.split(separator: "/").last ?? "")"
                }
                if results {
                    protection = "Review only. Saved Claude Code tool results."
                    discovery = "Claude Code session · saved tool results"
                    projectName = projectName ?? path.split(separator: "/").dropLast(2).last.map(String.init)
                }
                if rule.relativePath == ".cache/huggingface/hub",
                   path.hasSuffix("/blobs") || path.hasSuffix("/.locks") {
                    protection = "Review only. Shared Hugging Face cache data."
                }
                if protection == nil && insideProtectedDirectory(path) {
                    protection = "Contains read-only app or recovery data"
                }
                // Large project caches never need a removal fingerprint.
                var hash = SHA256()
                if protection == nil, let index { hash.update(data: Data("\(host)\0\(target.id)\0\(path)\0\(index)\0".utf8)) }
                for (lineIndex, line) in lines.enumerated() {
                    if lineIndex > 0 && lineIndex.isMultiple(of: 512) { try Task.checkCancellation() }
                    if line == "store" {
                        if protection == nil { protection = "Contains protected app data, project files or model weights" }
                        continue
                    }
                    if line == "sensitive" {
                        protection = "Contains possible credentials or configuration"
                        continue
                    }
                    if line == "git" {
                        protection = "Contains a Git repository or worktree"
                        continue
                    }
                    let fields = line.split(separator: " ")
                    guard fields.count == 8, let mode = UInt32(fields[2], radix: 16),
                          let links = Int(fields[3]), let blocks = Int64(fields[4]),
                          blocks >= 0, blocks <= (Int64.max - bytes) / 512,
                          let modified = Int64(fields[6]) else { throw Failure.invalid }
                    let type = mode & 0xf000
                    if tag == "editor", !measured, type != 0x4000 {
                        note(path, .limited, "Skipped a chat folder that was no longer a directory.")
                        continue items
                    }
                    if agent != nil, !measured, type != (layout == .directory ? 0x4000 : 0x8000) {
                        note(path, .limited, "Skipped an OpenClaw store whose file type changed.")
                        continue items
                    }
                    measured = true
                    if standalone, type != 0x8000 {
                        note(path, .limited, "Skipped a model path that was no longer a regular file.")
                        continue items
                    }
                    let shared = type == 0x8000 && links != 1
                    if shared || ![0x8000, 0x4000, 0xa000].contains(type) {
                        protection = "Contains a shared or special file"
                    }
                    // Count each device/inode once while inspecting every link.
                    if shared {
                        let key = "\(target.id):\(fields[0]):\(fields[1])"
                        if sharedFiles[key] == nil {
                            sharedFiles[key] = blocks * 512
                            bytes += blocks * 512
                        }
                    } else {
                        bytes += blocks * 512
                    }
                    latest = max(latest, modified)
                    if protection == nil { hash.update(data: Data("\(line)\n".utf8)) }
                }
                guard (!standalone && tag != "editor" && agent == nil) || measured else { throw Failure.invalid }
                if rule.relativePath == "apptec-agent" && path.hasSuffix("/worktrees") {
                    protection = "Reserved for Git worktrees"
                }
                if incomplete {
                    guard measured else { continue }
                    protection = "Some contents could not be checked"
                }
                // Never issue a removal fingerprint for a protected item.
                var fingerprint = ""
                if protection == nil {
                    hash.update(data: Data("complete".utf8))
                    fingerprint = hash.finalize().map { String(format: "%02x", $0) }.joined()
                }
                let item = AIItem(target: target, tool: itemRule.tool, kind: itemRule.kind, path: path,
                                  bytes: bytes, modified: Date(timeIntervalSince1970: TimeInterval(latest)),
                                  fingerprint: fingerprint, protection: protection, project: projectName,
                                  discovery: discovery, linkedBytes: sharedFiles)
                batch.append(item)
            }
            // A malformed stat row can invalidate the pairing of the entire batch.
            for item in batch {
                // A project can also be a configured home. Count the path once
                // and preserve the more restrictive result of the two scans.
                if let position = seen[item.id] {
                    if item.protection != nil && report.items[position].protection == nil {
                        report.items[position] = item
                    }
                } else {
                    seen[item.id] = report.items.count
                    report.items.append(item)
                }
            }
        }
    }

    // The same allowlist runs for both scan and remove. The script is constant:
    // paths and rule data are positional arguments, never shell source.
    private static let script = #"""
    set -u
    export LC_ALL=C PATH=/bin:/usr/bin:/sbin:/usr/sbin
    unset CDPATH
    host=$1 id=$2 wanted=$3 expected=$4 store_markers=$5 docker_mounts=$6 working_dir=$7 project_markers=$8
    instruction_names=$9
    shift 9
    scan_mode=$1 chat_folders=$2 copilot_folders=$3 model_roots=:$4:
    codex_databases=$5 codex_folders=:$6: claude_folders=:$7: hf_folders=:$8:
    agent_stores=$9
    shift 9
    copilot_dirs=:$1: vllm_dirs=:$2: agent_dirs=:$3: project_exclusions=$4 cache_manifests=$5
    shift 5
    gguf= safetensors=
    if [ "$scan_mode" = deep ]; then gguf='?*.gguf' safetensors='?*.safetensors'; fi
    fmt='%d %i %f %h %b %s %Y %Z'
    export fmt
    for tool in stat find; do command -v "$tool" >/dev/null || exit 44; done
    [ -r /proc/self/mountinfo ] || exit 44
    # Verification runs inside the container only during removal.
    if ! command -v sha256sum >/dev/null; then
        [ -z "$wanted" ] || exit 44
        printf 'readonly\0'
    fi

    # A discovery root can have mounted descendants. A measured item cannot.
    overlaps_mount() {
        case "$mount" in *\\*) mount=$(printf '%b.' "$mount") || exit 44; mount=${mount%.} ;; esac
        [ "$mount" != / ] || return 0
        case "$1/" in "$mount/"*) return 0 ;; esac
        if [ "$2" != parent ]; then
            case "$mount/" in "$1/"*) return 0 ;; esac
        fi
        return 1
    }
    # Check Docker's declared destinations and the live kernel mount table,
    # including same-device bind mounts created since the inspection.
    unmounted() {
        pending=$docker_mounts
        while [ -n "$pending" ]; do
            mount=${pending%%:*}
            pending=${pending#*:}
            overlaps_mount "$1" "${2:-}" && return 1
        done
        rootSeen=
        while IFS=' ' read -r number parent device source mount rest; do
            case "$mount" in
                /) rootSeen=yes; continue ;;
                /*) ;;
                *) exit 44 ;;
            esac
            overlaps_mount "$1" "${2:-}" && return 1
        done < /proc/self/mountinfo
        [ -n "$rootSeen" ] || exit 44
    }
    # Don't reread a large mount table for every absent catalog entry.
    # With nested mounts, check each path before even testing existence.
    discovery_root() {
        nested_mounts=no
        unmounted "$1" && return 0
        nested_mounts=yes
        unmounted "$1" parent
    }
    physical() {
        [ ! -L "$1" ] && [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ] &&
            [ "$(cd -P "$1" && printf '%s.' "$PWD")" = "$1." ]
    }
    # Check the tool's parent directories too. HOME can itself be a checkout.
    eligible_root() {
        parent_path=$base
        while [ -n "$parent_path" ]; do
            if [ -d "$parent_path" ]; then
                if [ ! -x "$parent_path" ]; then denied "$parent_path"; return 1; fi
                if [ "$nested_mounts" = yes ] && ! unmounted "$parent_path/.git" parent; then return 1; fi
                [ ! -e "$parent_path/.git" ] && [ ! -L "$parent_path/.git" ] || return 1
            fi
            parent_path=${parent_path%/*}
        done
    }
    metadata() {
        # Build find predicates from the same catalog on scan and removal.
        candidate=$1 markers=$store_markers:
        set --
        while [ -n "$markers" ]; do
            marker=${markers%%:*}
            markers=${markers#*:}
            case "$marker" in
                */) set -- "$@" -o -type d -path "*/${marker%/}" ;;
                */*) set -- "$@" -o -type f -path "*/$marker" ;;
                *) set -- "$@" -o -type f -iname "$marker" ;;
            esac
        done
        shift # Drop the leading -o.
        # A temporary folder can hold the only copy of trained weights.
        # Keep the dedicated model stores on their existing review policy.
        case "$model_roots" in
            *":${relative:-}:"*) ;;
            *) set -- "$@" -o -type f -iname '?*.gguf' -o -type f -iname '?*.safetensors' ;;
        esac
        # Emit protection markers in addition to the metadata. Even a protected
        # file needs its own size and timestamp in the inventory.
        find "$candidate" -xdev \( ! -name .git -o -exec /bin/sh -c 'echo git' \; \) \
            \( ! \( "$@" \) -o -exec /bin/sh -c 'echo store' sh {} + \) \
            \( ! \( -iname auth.json -o -iname .credentials.json -o -iname credentials.json \
                  -o -iname .claude.json -o -iname config.toml -o -iname settings.json \
                  -o -iname .env -o -iname .ssh -o -iname .gnupg -o -iname .aws \) \
               -o -exec /bin/sh -c 'echo sensitive' \; \) \
            -exec stat -c "$fmt" {} +
    }
    remove_item() {
        dir=${wanted%/*}
        file=./${wanted##*/}
        cd -P "$dir" && [ "$PWD" = "$dir" ] && [ ! -L "$file" ] || exit 42
        if [ "$layout" = files ]; then
            ancestor=$dir
            while [ "$ancestor" != "$base" ]; do
                [ ! -e "$ancestor/.git" ] && [ ! -L "$ancestor/.git" ] || exit 42
                ancestor=${ancestor%/*}
            done
        fi
        # Freeze the candidate names before verification. A second recursive
        # delete would also take children created after the fingerprint check.
        manifest=
        if [ -d "$file" ]; then
            command -v base64 >/dev/null && command -v xargs >/dev/null || exit 44
            # POSIX sh reports only base64's exit status. Signal find failures
            # outside the encoded stream with a character absent from base64.
            manifest=$({
                { find "$file" -xdev -depth -print0 || printf '!' >&3; } | base64
            } 3>&1) || exit 44
            case "$manifest" in ''|*'!'*) exit 42 ;; esac
        fi
        # Metadata includes identity, mode, size, ctime and mtime for every
        # descendant. The marker is omitted on a failed traversal.
        actual=$({
            printf '%s\0' "$host" "$id" "$wanted" "$index"
            metadata "$file" && printf complete
        } | sha256sum) || exit 44
        [ "${actual%% *}" = "$expected" ] && unmounted "$base" && [ ! -L "$file" ] || exit 42
        if [ -n "${manifest:-}" ]; then
            # No recursive removal. New children keep a directory nonempty.
            # Resolve each parent physically so a substituted link fails closed.
            printf '%s' "$manifest" | base64 -d | xargs -0 /bin/sh -c '
                root=$PWD
                for path do
                    case "$path" in ./*) ;; *) exit 255 ;; esac
                    parent=$root/${path#./}
                    parent=${parent%/*}
                    cd -P "$parent" && [ "$PWD" = "$parent" ] || exit 255
                    name=./${path##*/}
                    if [ -d "$name" ] && [ ! -L "$name" ]; then
                        rmdir "$name" || exit 255
                    else
                        rm "$name" || exit 255
                    fi
                done
            ' sh || exit 43
        else
            rm "$file" || exit 43
        fi
        [ ! -e "$file" ] && [ ! -L "$file" ] || exit 43
        echo removed
        exit 0
    }
    reserve() {
        # Only resolve aliases to protect the physical target. Never scan via them.
        case "$1" in
            /*) unmounted "$1" parent && (cd -P "$1" 2>/dev/null && printf '%s.' "$PWD") || printf '%s.' "$1" ;;
        esac
    }
    tool_home() {
        case "$1." in
            "$codex_home"|"$claude_home"|"$cache_home"|"$data_home"|"$hf_home"|"$torch_home") return 0 ;;
            "$copilot_home"|"$vllm_home"|"$openclaw_home") return 0 ;;
        esac
        return 1
    }
    # A relocated home can also be a workspace, or its logs can coincide
    # with a different tool's catalog. Reserve only the named subtrees.
    named_store() {
        [ -n "$2" ] || return 1
        case "$1" in
            "${2%.}/"*)
                branch=${1#"${2%.}/"}
                case "$3" in *":${branch%%/*}:"*) return 0 ;; esac ;;
        esac
        return 1
    }
    configured_store() {
        [ -n "$extra_homes" ] && {
            named_store "$1" "$copilot_home" "$copilot_dirs" ||
            named_store "$1" "$vllm_home" "$vllm_dirs" ||
            named_store "$1" "$openclaw_home" "$agent_dirs"
        }
    }
    # Direct overrides can name a project or a mixed cache. Only these children
    # belong to the model inventory. Ollama owns blobs when both share a root.
    model_store() {
        if [ -n "$ollama_models" ]; then
            case "$1/" in
                "${ollama_models%.}/blobs/"*|"${ollama_models%.}/manifests/"*) model_tool=ollama; return 0 ;;
            esac
        fi
        if [ -n "$hf_hub" ]; then
            case "$1/" in
                "${hf_hub%.}/"*)
                    child_path=${1#"${hf_hub%.}/"}
                    case "${child_path%%/*}" in
                        blobs|.locks|models--?*|datasets--?*|spaces--?*|kernels--?*) model_tool=hub; return 0 ;;
                    esac ;;
            esac
        fi
        return 1
    }
    overlaps_model() {
        for models in "$ollama_models" "$hf_hub"; do
            [ -n "$models" ] || continue
            case "$1/" in "${models%.}/"*) return 0 ;; esac
            if [ "${2:-}" != parent ]; then
                case "$models" in "$1/"*) return 0 ;; esac
            fi
        done
        return 1
    }
    contains_home() {
        # When model homes share a hub, PyTorch owns its individual checkpoints.
        if [ "$relative" = .cache/huggingface/hub ] && [ "$1" = "$base/checkpoints" ]; then
            case "$base" in "${torch_home%.}/hub"|*/.cache/torch/hub|"${cache_home%.}/torch/hub") return 0 ;; esac
        fi
        for reserved in "${user_home_path%.}" "${codex_home%.}" "${claude_home%.}" "${cache_home%.}" \
                        "${data_home%.}" "${hf_home%.}" "${torch_home%.}" \
                        "${copilot_home%.}" "${vllm_home%.}" "${openclaw_home%.}"; do
            case "$reserved/" in "$1/"*) return 0 ;; esac
            # Don't cross into a nested home during session or scratch removal.
            case "$reserved/" in "$base/"*) case "$1/" in "$reserved/"*) return 0 ;; esac ;; esac
        done
        return 1
    }
    skipped() {
        [ -n "$wanted" ] || printf 'skip\0%s\0' "${1:-$base}"
    }
    denied() {
        [ -n "$wanted" ] || printf 'denied\0%s\0' "$1"
    }
    inspect_item() {
        if [ -L "$1" ]; then skipped "$1"; return; fi
        [ -e "$1" ] || return
        if [ "$area" != uid ] && [ "$area" != models ] && contains_home "$1"; then skipped "$1"; return; fi
        label=$index
        if [ "$area" != models ] && overlaps_model "$1"; then
            # An enclosing aggregate already accounts for all nested model bytes.
            case "$ollama_models" in "$1."|"$1/"*) ollama_path= ;; esac
            case "$hf_hub" in "$1."|"$1/"*) hub_path= ;; esac
            case "$index" in [0-9]*) label=?$index ;; esac
        fi
        printf '%s\0' "$label" 1 "$1"
        metadata "$1" 2>/dev/null || echo incomplete
        printf '\0'
    }
    direct_models() {
        physical "$home" || { skipped "$home"; return; }
        # Reuse the tool's catalog index with a read-only tag.
        while [ "$#" -gt 0 ]; do
            case "$3" in
                .ollama/models) ollama_index=@$1 ;;
                .cache/huggingface/hub) hub_index=@$1 ;;
            esac
            shift 4
        done
        for entry in "$home"/* "$home"/.locks; do
            model_store "$entry" || continue
            case "$model_tool" in
                ollama) [ "$home" = "$ollama_path" ] || continue; index=$ollama_index ;;
                hub) [ "$home" = "$hub_path" ] || continue; index=$hub_index ;;
            esac
            if [ "$nested_mounts" = yes ] && ! unmounted "$entry"; then skipped "$entry"; continue; fi
            if [ -L "$entry" ]; then skipped "$entry"; continue; fi
            [ -d "$entry" ] || continue
            if [ "$nested_mounts" = no ] && ! unmounted "$entry"; then skipped "$entry"; continue; fi
            inspect_item "$entry"
        done
        printf 'models\0%s\0' "$home"
    }
    # A mounted child only excludes that store, leaving its siblings visible.
    storage_directory() {
        if [ "$nested_mounts" = yes ] && ! unmounted "$1" "$2"; then skipped "$1"; return 1; fi
        if [ -L "$1" ]; then skipped "$1"; return 1; fi
        [ -d "$1" ] || return 1
        if [ ! -r "$1" ] || [ ! -x "$1" ]; then denied "$1"; return 1; fi
        model_store "$1" && return 1
        if [ "$2" = leaf ]; then
            if [ "$nested_mounts" = no ] && ! unmounted "$1"; then skipped "$1"; return 1; fi
            if ! physical "$1"; then skipped "$1"; return 1; fi
        fi
        return 0
    }
    editor_chats() {
        if [ "$editor_remaining" -le 0 ]; then printf 'editor-limit\0%s\0' "$base"; return 1; fi
        editor_remaining=$((editor_remaining - 1))
        chat_names=$2:
        while [ -n "$chat_names" ]; do
            chat=$1/${chat_names%%:*}
            chat_names=${chat_names#*:}
            storage_directory "$chat" leaf || continue
            inspect_item "$chat"
        done
        return 0
    }
    editor_workspaces() {
        editor_remaining=4096
        for workspace in "$base"/* "$base"/.[!.]* "$base"/..?*; do
            [ "${workspace##*/}" != .git ] || continue
            storage_directory "$workspace" parent || continue
            editor_chats "$workspace" "$chat_folders" || return
            for extension in "$workspace"/[gG][iI][tT][hH][uU][bB].[cC][oO][pP][iI][lL][oO][tT]-[cC][hH][aA][tT]; do
                storage_directory "$extension" parent || continue
                editor_chats "$extension" "$copilot_folders" || return
            done
        done
    }
    # Single-file discoveries never need a recursive walk, even if the
    # filename is replaced by a directory between detection and stat.
    inspect_file() {
        printf '%s\0%s\0%s\0' "$1" 1 "$2"
        stat -c "$fmt" "$2" 2>/dev/null || echo incomplete
        printf '\0'
    }
    openclaw_agents() {
        agent_remaining=4096
        for agent in "$base"/* "$base"/.[!.]* "$base"/..?*; do
            [ "${agent##*/}" != .git ] || continue
            storage_directory "$agent" parent || continue
            if [ "$agent_remaining" -le 0 ]; then printf 'agent-limit\0%s\0' "$base"; return; fi
            agent_remaining=$((agent_remaining - 1))
            # Never enumerate the agent's configuration or database folder.
            agent_paths=$agent_stores: agent_parent=
            while [ -n "$agent_paths" ]; do
                store=${agent_paths%%:*}
                agent_paths=${agent_paths#*:}
                path=$agent/${store%/}
                case "$store" in
                    */)
                        storage_directory "$path" leaf || continue
                        inspect_item "$path"
                        continue ;;
                esac
                if [ "${path%/*}" != "$agent_parent" ]; then
                    agent_parent=${path%/*} accessible=no
                    if storage_directory "$agent_parent" parent && physical "$agent_parent"; then accessible=yes; fi
                fi
                [ "$accessible" = yes ] || continue
                if [ "$nested_mounts" = yes ] && ! unmounted "$path"; then skipped "$path"; continue; fi
                if [ -L "$path" ]; then skipped "$path"; continue; fi
                [ -f "$path" ] || continue
                if [ "$nested_mounts" = no ] && ! unmounted "$path"; then skipped "$path"; continue; fi
                inspect_file "$index" "$path"
            done
        done
    }
    numbered_workspace() {
        case "$1" in /tmp/*) workspace=${1#/tmp/} ;; *) return 1 ;; esac
        workspace=${workspace%%/*}
        case "${workspace%-*}" in apptec-agent|claude|codex) ;; *) return 1 ;; esac
        case "${workspace##*-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
    }
    # Mixed stores have a local root, but some direct branches cross mounts.
    # Reject the entire branch before checking even its type or existence.
    local_entry() {
        if ! unmounted "$1" || [ -L "$1" ]; then skipped "$1"; return 1; fi
        [ -e "$1" ] || return 1
        split_remaining=$((split_remaining - 1))
        if [ "$split_remaining" -lt 0 ]; then printf 'store-limit\0%s\0' "$base"; return 1; fi
        return 0
    }
    session_find() {
        if [ "$split_store" = no ]; then find "$base" "$@"; return; fi
        # Starting below the root must not bypass find's Git boundary.
        if ! unmounted "$base/.git" parent || [ -L "$base/.git" ] || [ -e "$base/.git" ]; then
            skipped
            return
        fi
        # Prepend bounded groups of absolute paths to the same find expression.
        session_count=0 session_complete=yes
        for entry in "$base"/* "$base"/.[!.]* "$base"/..?*; do
            if ! local_entry "$entry"; then [ "$split_remaining" -ge 0 ] || break; continue; fi
            set -- "$entry" "$@"
            session_count=$((session_count + 1))
            if [ "$session_count" -eq 16 ]; then
                find "$@" || session_complete=no
                shift "$session_count"
                session_count=0
            fi
        done
        if [ "$session_count" -gt 0 ]; then find "$@" || session_complete=no; fi
        [ "$session_complete" = yes ]
    }
    visit() {
        area=$1 home=$2
        shift 2
        case "$home/" in /*/../*|*/./*|*//*|*/.git/*) return ;; /*) ;; *) return ;; esac
        # A numbered workspace has one read-only aggregate, even when it
        # contains a configured home. Never authorize a nested cleanup rule.
        if [ "$area" != uid ] && numbered_workspace "$home"; then return; fi
        model_store "$home" && return
        if ! discovery_root "$home" || [ -L "$home" ]; then skipped "$home"; return; fi
        [ -d "$home" ] || return
        if [ ! -x "$home" ]; then denied "$home"; return; fi
        if [ "$area" = models ]; then direct_models "$@"; return; fi
        while [ "$#" -gt 0 ]; do
            index=$1 scope=$2 base="$home/$3" layout=$4 relative=$3
            shift 4
            if [ "$layout" = editor ] && [ "$area" != home ]; then
                [ "$area" = project ] && [ "$scan_mode" = deep ] || continue
            fi
            case "$area" in
                .codex|.claude|.cache|.local/share|.cache/huggingface|.cache/torch|.copilot|.cache/vllm|.openclaw)
                    [ "$scope" = home ] || continue
                    case "$relative" in "$area"/*) base=$home/${relative#"$area"/} ;; *) continue ;; esac
                    # A configured home can also be a workspace. Keep the catalog's
                    # own directory names out of the later project walk.
                    if [ "$layout" != file ]; then
                        store=${relative#*/}
                        case "$area:$home." in
                            ".codex:$codex_home") codex_dirs=$codex_dirs:${store%%/*}: ;;
                            ".claude:$claude_home") claude_dirs=$claude_dirs:${store%%/*}: ;;
                            ".cache:$cache_home") cache_dirs=$cache_dirs:${store%%/*}: ;;
                        esac
                    fi
                    if [ "$area" = .openclaw ]; then index=openclaw-state
                    elif [ "$uncertain" = yes ]; then index=?$index; fi ;;
                uid) [ "$scope" = uid ] && [ "${home%-*}" = "/tmp/$relative" ] || continue; base=$home ;;
                scratch) [ "$scope" = scratch ] || continue; base=$home ;;
                project)
                    [ -z "$wanted" ] || return
                    if [ "$scope" = profile ]; then
                        case "${relative%%/*}" in
                            .codex) [ "$found_codex" = yes ] || continue ;;
                            .claude) [ "$found_claude" = yes ] || continue ;;
                            *) continue ;;
                        esac
                        base="$home/${relative#*/}"
                    elif [ "$scope" = database ]; then
                        [ "$search_profiles" = yes ] || continue
                    elif [ "${scope%%:*}" = build ]; then
                        case "$project_manifests" in *":${scope#*:}:"*) ;; *) continue ;; esac
                    elif [ "$scope" = scratch ]; then
                        if [ "$nested_mounts" = yes ] && ! unmounted "$home/worktrees" parent; then continue; fi
                        [ ! -L "$home/worktrees" ] && [ -d "$home/worktrees" ] || continue
                    else
                        [ "$scope" = home ] || continue
                    fi
                    # Specialized inventory batches keep their own read-only tags.
                    case "$index" in [0-9]*) index=!$index ;; esac ;;
                *) [ "$scope" = "$area" ] || continue ;;
            esac
            # A direct model root is checked one named child at a time.
            if [ "$area" != uid ] && { [ "$base." = "$ollama_models" ] || [ "$base." = "$hf_hub" ]; }; then continue; fi
            split_store=no
            if [ "$nested_mounts" = yes ]; then
                # A renamed group is a search root, never a measured or removable item.
                if [ "$area" = scratch ]; then
                    if ! unmounted "$base/.git" parent; then skipped; continue; fi
                elif [ "$layout" = editor ] || [ "$layout" = openclaw ]; then
                    if ! unmounted "$base" parent; then skipped; continue; fi
                elif ! unmounted "$base"; then
                    # A local child beside a mount is useful for inventory. Removal
                    # continues to require the entire catalog location to be clear.
                    if [ -z "$wanted" ] && { [ "$layout" = children ] || [ "$layout" = files ]; } &&
                        unmounted "$base" parent; then
                        split_store=yes split_remaining=4096
                        case "$index" in [0-9]*) index=^$index ;; esac
                    else skipped; continue; fi
                fi
            fi
            if [ "$layout" = openclaw ] && [ "$area" != .openclaw ] && [ -L "$home/${relative%%/*}" ]; then
                skipped
                continue
            fi
            [ -e "$base" ] || [ -L "$base" ] || continue
            if [ "$nested_mounts" = no ] && ! unmounted "$base"; then skipped; continue; fi
            if configured_store "$base"; then
                [ -z "$wanted" ] || continue
                case "$index" in [0-9]*) index=?$index ;; esac
            fi
            # If this is a tool home, do not offer its children as generic scratch.
            if [ "$area" != uid ] && {
                [ "$base" -ef "$CODEX_HOME" ] || [ "$base" -ef "$CLAUDE_CONFIG_DIR" ] ||
                [ "$base" -ef "$XDG_CACHE_HOME" ] || [ "$base" -ef "$HOME" ] || tool_home "$base" ||
                model_store "$base"
            }; then continue; fi
            if [ -n "$wanted" ]; then
                case "$layout" in
                    children)
                        if [ "$relative" = .cache/huggingface/hub ]; then
                            case "${wanted##*/}" in blobs|.locks) continue ;; esac
                        fi
                        if [ "$relative" = apptec-agent ]; then
                            session=${wanted#"$base/"}
                            session=$base/${session%%/*}
                            if [ -d "$session/worktrees" ]; then
                                [ "$wanted" = "$session/scratch" ] && physical "$session" &&
                                    [ ! -e "$session/.git" ] && [ ! -L "$session/.git" ] || continue
                            else
                                [ "${wanted%/*}" = "$base" ] || continue
                            fi
                        else
                            [ "${wanted%/*}" = "$base" ] || continue
                        fi ;;
                    directory|file) [ "$wanted" = "$base" ] || continue ;;
                    files)
                        case "$wanted" in "$base"/*.jsonl) ;; *) continue ;; esac
                        # A previous scan may have offered a saved tool output as a transcript.
                        if [ "${relative%%/*}" = .claude ]; then
                            case "${wanted#"$base"/}" in tool-results/*|*/tool-results/*) continue ;; esac
                        fi ;;
                esac
                # The outer session rule must defer to a nested home's own
                # rules. Only a matching, eligible fingerprint can remove it.
                if contains_home "$wanted" || overlaps_model "$wanted"; then continue; fi
            fi
            if [ "$area" != project ]; then
                if ! eligible_root; then skipped; continue; fi
            elif [ "$layout" = editor ] || [ "$layout" = openclaw ]; then
                # Revisit an overlapping home only when the home pass skipped a Git checkout.
                case "$home" in
                    "$HOME") eligible_root && continue ;;
                    /home/.*|/home/*/*) ;;
                    /home/*) eligible_root && continue ;;
                esac
            fi
            boundary=$base
            if [ "$layout" = file ]; then
                [ -f "$base" ] && [ ! -L "$base" ] || { skipped; continue; }
                boundary=${base%/*}
            fi
            if [ ! -L "$boundary" ] && [ -d "$boundary" ] && { [ ! -r "$boundary" ] || [ ! -x "$boundary" ]; }; then
                denied "$boundary"
                continue
            fi
            if ! physical "$boundary"; then
                skipped
                continue
            fi
            if [ -n "$wanted" ]; then
                remove_item
            fi
            if [ "$area" = scratch ]; then
                search_workers "$base" 1 "$nested_mounts"
                continue
            fi
            case "$layout" in
                editor) editor_workspaces ;;
                openclaw) openclaw_agents ;;
                directory|file) inspect_item "$base" ;;
                children)
                    for entry in "$base"/* "$base"/.[!.]* "$base"/..?*; do
                        if [ "$split_store" = yes ] && ! local_entry "$entry"; then
                            [ "$split_remaining" -ge 0 ] || break
                            continue
                        fi
                        if [ "$relative" = apptec-agent ] && physical "$entry" && [ -d "$entry/worktrees" ]; then
                            if [ ! -e "$entry/.git" ] && [ ! -L "$entry/.git" ] && [ -d "$entry/scratch" ]; then
                                inspect_item "$entry/scratch"
                            fi
                            inspect_item "$entry/worktrees"
                        else
                            inspect_item "$entry"
                        fi
                    done ;;
                files)
                    if overlaps_model "$base" parent; then
                        case "$index" in [0-9]*) index=?$index ;; esac
                    fi
                    outputs=
                    if [ "${relative%%/*}" = .claude ]; then outputs="~$index"; fi
                    session_find -xdev -type d -exec /bin/sh -c '
                            folder=$1 root=$2 outputs=$3
                            shift 3
                            skip() { printf "skip\0%s\0" "$folder"; exit 0; }
                            [ ! -e "$folder/.git" ] && [ ! -L "$folder/.git" ] || skip
                            for reserved do [ "$folder." != "$reserved" ] || skip; done
                            [ -n "$outputs" ] && [ "${folder##*/}" = tool-results ] || exit 1
                            # Only group <project>/<session UUID>/tool-results. Prune
                            # other output folders without offering individual JSONL.
                            session=${folder%/*}
                            project=${session%/*}
                            [ "${project%/*}" = "$root" ] || skip
                            case "${session##*/}" in
                                *[!0-9a-fA-F-]*|*-*-*-*-*-*) skip ;;
                                ????????-????-????-????-????????????) ;;
                                *) skip ;;
                            esac
                            for reserved do
                                case "${reserved%.}/" in "$folder/"*) skip ;; esac
                            done
                            printf "%s\0" "$outputs" 1 "$folder"
                            # Escape the inner placeholder so the outer find leaves it intact.
                            find "$folder" -xdev -exec stat -c "$fmt" \{\} + || echo incomplete
                            printf "\0"
                        ' sh {} "$base" "$outputs" "$user_home_path" "$codex_home" "$claude_home" "$cache_home" \
                            "$data_home" "$hf_home" "$torch_home" "$ollama_models" "$hf_hub" \
                            "$copilot_home" "$vllm_home" "$openclaw_home" \; \
                        -prune -o -type f \( -name '*.jsonl' -o -iname "$gguf" -o -iname "$safetensors" \) \
                        -exec /bin/sh -c '
                            index=$1
                            shift
                            if rows=$(stat -c "$fmt" "$@"); then
                                printf "%s\0" "$index" "$#" "$@"
                                printf "%s\n\0" "$rows"
                            else
                                # Partial output cannot be paired safely with the paths.
                                for path do
                                    printf "%s\0" "$index" 1 "$path"
                                    stat -c "$fmt" "$path" || echo incomplete
                                    printf "\0"
                                done
                            fi
                        ' sh "$index" {} + 2>/dev/null || denied "$base" ;;
            esac
        done
        # A workspace root gets one coverage record after its children.
        if [ -z "$wanted" ] && [ "$area" != scratch ] && [ "$area" != uid ] && [ "$home" != "${tree_root:-}" ]; then
            printf 'checked\0%s\0' "$home"
        fi
    }
    unpaired_scratch() {
        unmounted "$1/worktrees" parent && [ ! -L "$1/worktrees" ] && [ ! -d "$1/worktrees" ]
    }
    # Only search unmounted branches. A measured scratch directory must be
    # entirely clear of mounts even when its siblings are on other filesystems.
    search_workers() {
        remaining=$((remaining - 1))
        if [ "$3" = yes ] && ! unmounted "$1/worktrees" parent; then
            skipped "$1/worktrees"
        elif [ ! -L "$1/worktrees" ] && [ -d "$1/worktrees" ]; then
            if ! unmounted "$1/scratch" || [ -L "$1/scratch" ]; then
                skipped "$1/scratch"
            elif [ -d "$1/scratch" ]; then
                if physical "$1/scratch"; then inspect_item "$1/scratch"; else denied "$1/scratch"; fi
            fi
        fi
        for child in "$1"/* "$1"/.[!.]* "$1"/..?*; do
            case "${child##*/}" in
                worktrees|.git|node_modules|.venv) continue ;;
                scratch) unpaired_scratch "$1" || continue ;;
            esac
            if [ "$child." = "$user_home_path" ] || tool_home "$child" || model_store "$child"; then continue; fi
            nested_mounts=no
            if [ "$3" = yes ] && ! discovery_root "$child"; then skipped "$child"; continue; fi
            [ ! -L "$child" ] && [ -d "$child" ] || continue
            if [ "$2" -ge 6 ] || [ "$remaining" -le 0 ]; then limited=yes; return; fi
            if [ ! -r "$child" ] || [ ! -x "$child" ]; then denied "$child"; continue; fi
            if [ "$nested_mounts" = yes ] && ! unmounted "$child/.git" parent; then skipped "$child"; continue; fi
            if [ -e "$child/.git" ] || [ -L "$child/.git" ]; then
                skipped "$child"
                continue
            fi
            search_workers "$child" "$(($2 + 1))" "$nested_mounts"
        done
    }
    # Recognize renamed homes only from independent catalog markers. A mounted
    # or linked marker cannot turn an ordinary project into a tool home.
    profile_marker() {
        if [ "$4" = yes ] && ! unmounted "$1/$2" parent; then return 1; fi
        [ ! -L "$1/$2" ] || return 1
        if [ "$3" = file ]; then [ -f "$1/$2" ]; else [ -d "$1/$2" ]; fi
    }
    codex_layout() {
        [ "$1." != "$codex_home" ] || return 1
        profile_marker "$1" sessions dir "$2" || profile_marker "$1" archived_sessions dir "$2" || return 1
        stores=$codex_databases:
        while [ -n "$stores" ]; do
            profile_marker "$1" "${stores%%:*}" file "$2" && return 0
            stores=${stores#*:}
        done
        return 1
    }
    claude_layout() {
        [ "$1." != "$claude_home" ] && profile_marker "$1" history.jsonl file "$2" &&
            profile_marker "$1" projects dir "$2" && profile_marker "$1" file-history dir "$2"
    }
    # WORKDIR may be inside a measured copy. Never look for marker files
    # in ancestors above the project roots.
    project_roots="/workspace /workspaces /projects /app /src /code"
    inside_workspace() {
        for folder in "$working_dir" $project_roots; do
            [ -n "$folder" ] || continue
            case "$1/" in "$folder/"*) return 0 ;; esac
        done
        return 1
    }
    # WORKDIR must respect the same boundaries as a walk from a parent root.
    project_directory() {
        model_store "$1" && return 1
        configured_store "$1" && return 1
        # An ignored override equal to HOME must not hide the project's protections.
        # Only accept a shared root after visiting its configured catalog.
        # Aliases and rejected overrides must keep their previous boundaries.
        if [ "$1." != "$user_home_path" ] && tool_home "$1"; then
            case "$tree_root/" in "$1/"*) ;; *) return 1 ;; esac
            if [ "$1." = "$codex_home" ] && [ -z "$codex_dirs" ]; then return 1; fi
            if [ "$1." = "$claude_home" ] && [ -z "$claude_dirs" ]; then return 1; fi
            if [ "$1." = "$cache_home" ] && [ -z "$cache_dirs" ]; then return 1; fi
        fi
        if [ "${1%/*}." = "$codex_home" ]; then
            case "$codex_dirs" in *":${1##*/}:"*) return 1 ;; esac
        fi
        if [ "${1%/*}." = "$claude_home" ]; then
            case "$claude_dirs" in *":${1##*/}:"*) return 1 ;; esac
        fi
        if [ "${1%/*}." = "$cache_home" ]; then
            case "$cache_dirs" in *":${1##*/}:"*) return 1 ;; esac
        fi
        if [ "${1%/*}." = "$hf_home" ]; then
            case "$hf_folders" in *":${1##*/}:"*) return 1 ;; esac
        fi
        if [ "$scan_mode" = deep ]; then
            case "$codex_folders" in
                *":${1##*/}:"*)
                    if inside_workspace "${1%/*}" && codex_layout "${1%/*}" "${2:-$root_has_mounts}"; then return 1; fi ;;
            esac
            case "$claude_folders" in
                *":${1##*/}:"*)
                    if inside_workspace "${1%/*}" && claude_layout "${1%/*}" "${2:-$root_has_mounts}"; then return 1; fi ;;
            esac
        fi
        case "${1##*/}" in
            .git|worktrees|node_modules|.venv|__pycache__) return 1 ;;
            hub) [ "${1%/*}." != "$torch_home" ] || return 1 ;;
            opencode) [ "${1%/*}." != "$data_home" ] || return 1 ;;
            scratch) unpaired_scratch "${1%/*}" || return 1 ;;
            *) case ":$project_markers:$project_exclusions:" in *":${1##*/}:"*) return 1 ;; esac ;;
        esac
        return 0
    }
    # Several build caches can share one manifest. Probe each manifest once,
    # and check project instructions only when at least one manifest exists.
    project_builds() {
        project_manifests=: candidates=$cache_manifests:
        while [ -n "$candidates" ]; do
            manifest=${candidates%%:*}
            candidates=${candidates#*:}
            probe=$1/$manifest
            if [ "$nested_mounts" = yes ] && ! unmounted "$probe" parent; then continue; fi
            [ ! -L "$probe" ] && [ -f "$probe" ] || continue
            project_manifests=$project_manifests$manifest:
        done
        [ "$project_manifests" != : ] || return
        instructions=$instruction_names:
        while [ -n "$instructions" ]; do
            marker=${instructions%%:*}
            instruction=${marker%/}
            instructions=${instructions#*:}
            probe=$1/$instruction
            if [ "$nested_mounts" = yes ] && ! unmounted "$probe" parent; then continue; fi
            [ ! -L "$1/${instruction%%/*}" ] && [ ! -L "$probe" ] || continue
            # Personal Claude instructions do not identify a project.
            if [ "${instruction%%/*}" = .claude ] && {
                [ "$1." = "$user_home_path" ] || [ "$1/.claude." = "$claude_home" ] || [ "${1%/*}" = /home ]
            }; then continue; fi
            case "$marker" in
                */) [ -d "$probe" ] || continue ;;
                *) [ -f "$probe" ] || continue ;;
            esac
            return
        done
        project_manifests=:
    }
    # The caller checked the physical directory. Visit rechecks the mount
    # table before measuring any match, including inside a Git checkout.
    project() {
        project_root=$1
        shift
        project_builds "$project_root"
        found_codex=no found_claude=no
        if [ "$search_profiles" = yes ]; then
            codex_layout "$project_root" "$nested_mounts" && found_codex=yes
            claude_layout "$project_root" "$nested_mounts" && found_claude=yes
        fi
        if [ "$project_manifests" != : ] || [ "$found_codex" = yes ] || [ "$found_claude" = yes ]; then
            visit project "$project_root" "$@"
            return
        fi
        names=$project_markers:
        while [ -n "$names" ]; do
            probe=$project_root/${names%%:*}
            names=${names#*:}
            if [ "$nested_mounts" = yes ] && ! unmounted "$probe" parent; then skipped "$probe"; continue; fi
            if [ ! -L "$probe" ] && [ -e "$probe" ]; then
                visit project "$project_root" "$@"
                return
            fi
        done
    }
    model_filename() {
        case "$1" in
            ?*.[gG][gG][uU][fF]|?*.[sS][aA][fF][eE][tT][eE][nN][sS][oO][rR][sS]) return 0 ;;
            *) return 1 ;;
        esac
    }
    # A nested WORKDIR has its own budget and was already visited.
    project_children() {
        directory=$1
        shift
        for child in "$directory"/* "$directory"/.[!.]* "$directory"/..?*; do
            [ "$child" != "$working_dir" ] || continue
            case "${child##*/}" in .*) [ "$scan_mode" = deep ] || continue ;; esac
            # After the first omitted folder, avoid path and mount probes for
            # the other directory names. Reachable models have a separate budget.
            if [ "$limited" = yes ] && { [ "$depth" -ge 6 ] || [ "$remaining" -le 0 ]; }; then
                [ "$models_remaining" -gt 0 ] || return
                model_filename "${child##*/}" || continue
            fi
            project_directory "$child" || continue
            # A root without mounted descendants needs no mount-table read for
            # each ordinary file. The catalog rechecks every measured path.
            nested_mounts=no
            if [ "$root_has_mounts" = yes ] && ! discovery_root "$child"; then skipped "$child"; continue; fi
            if [ -L "$child" ]; then skipped "$child"; continue; fi
            if [ ! -d "$child" ]; then
                [ "$scan_mode" = deep ] || continue
                model_filename "${child##*/}" || continue
                [ -f "$child" ] || continue
                # Standalone files never consume the project directory budget.
                if [ "$models_remaining" -le 0 ]; then limited=yes; continue; fi
                if ! unmounted "$child"; then skipped "$child"; continue; fi
                models_remaining=$((models_remaining - 1))
                inspect_file model "$child"
                continue
            fi
            if [ "$depth" -ge 6 ] || [ "$remaining" -le 0 ]; then
                limited=yes
                if [ "$scan_mode" = deep ] && [ "$models_remaining" -gt 0 ]; then continue; fi
                return
            fi
            remaining=$((remaining - 1))
            if [ ! -r "$child" ] || [ ! -x "$child" ]; then denied "$child"; continue; fi
            if ! physical "$child"; then skipped "$child"; continue; fi
            project "$child" "$@"
            if [ "$scan_mode" = deep ]; then
                depth=$((depth + 1))
                project_children "$child" "$@"
                depth=$((depth - 1))
            fi
        done
    }
    project_tree() {
        tree_root=$1
        shift
        search_profiles=no
        case "$tree_root" in
            ''|/|/tmp|/tmp/*|/root|/home|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*) return ;;
        esac
        if ! discovery_root "$tree_root" || [ -L "$tree_root" ]; then skipped "$tree_root"; return; fi
        root_has_mounts=$nested_mounts
        [ -d "$tree_root" ] || return
        if [ ! -r "$tree_root" ] || [ ! -x "$tree_root" ]; then denied "$tree_root"; return; fi
        if ! physical "$tree_root"; then skipped "$tree_root"; return; fi
        ancestor=$tree_root
        while [ -n "$ancestor" ]; do
            if ! project_directory "$ancestor" yes; then skipped "$tree_root"; return; fi
            ancestor=${ancestor%/*}
        done
        # Keep exact WORKDIR matches on broad system paths without walking their children.
        case "$tree_root" in
            /bin|/sbin|/lib|/lib64|/etc|/run|/var|/var/lib|/var/tmp|/usr|/usr/local|/opt|/srv|/mnt)
                project "$tree_root" "$@"
                printf 'checked\0%s\0' "$tree_root"
                return ;;
        esac
        printf 'workspace\0%s\0' "$tree_root"
        if [ "$scan_mode" = deep ]; then search_profiles=yes; fi
        project "$tree_root" "$@"
        remaining=256 models_remaining=4096 depth=0 limited=
        [ "$scan_mode" != deep ] || remaining=4096
        project_children "$tree_root" "$@"
        if [ -n "$limited" ]; then printf 'limit\0%s\0' "$tree_root"
        else printf '%s\0%s\0' "$scan_mode" "$tree_root"; fi
    }
    # Alternate homes replace only the matching prefix of the catalog.
    # Never reinterpret a whole home or system directory as a tool's state.
    override_path() {
        case "$1/" in /*/../*|*/./*|*//*|*/.git/*) return 1 ;; /*) ;; *) return 1 ;; esac
        case "$1" in
            ''|"$HOME"|/root|/home|/tmp|/var|/var/lib|/var/local|/var/tmp|/usr|/usr/local) return 1 ;;
            /opt|/etc|/run|/srv|/mnt|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*) return 1 ;;
            /tmp/claude-[0-9]*|/tmp/apptec-agent/*/worktrees|/tmp/apptec-agent/*/worktrees/*) return 1 ;;
        esac
        [ "${1%/*}" != /home ] || return 1
        # A standard home already covered the exact default, including on removal.
        owner=${1%/"$2"}
        if [ "$owner" != "$1" ]; then
            case "$owner" in /root|"$HOME") return 1 ;; esac
            [ "${owner%/*}" != /home ] || return 1
        fi
        return 0
    }
    reserved_override() {
        if override_path "${1%/}" "$2"; then reserve "${1%/}"; fi
    }
    configured() {
        prefix=$1 location=${2%/}
        shift 2
        override_path "$location" "$prefix" || return
        case "$prefix" in
            .cache) cache_location=$location ;;
            .local/share|.cache/huggingface|.cache/torch|.cache/vllm)
                [ -z "$wanted" ] || return
                if [ "${prefix%%/*}" = .cache ] && [ -n "$cache_location" ] &&
                    [ "$location" = "$cache_location/${prefix#*/}" ]; then return; fi ;;
        esac
        uncertain=no
        case "$prefix:${location##*/}" in
            .cache:*|.codex:.codex|.codex:codex|.codex:codex[-_\ .]*|.claude:.claude|.claude:claude|.claude:claude[-_\ .]*) ;;
            *) uncertain=yes; [ -z "$wanted" ] || return ;;
        esac
        visit "$prefix" "$location" "$@"
    }
    : "${HOME:=}" "${CODEX_HOME:=}" "${CLAUDE_CONFIG_DIR:=}" "${XDG_CACHE_HOME:=}"
    : "${OLLAMA_MODELS:=}" "${HF_HUB_CACHE:=}" "${HF_HOME:=}"
    HOME=${HOME%/}
    cache_location= codex_dirs= claude_dirs= cache_dirs=
    user_home_path=$(reserve "$HOME")
    codex_home=$(reserve "$CODEX_HOME")
    claude_home=$(reserve "$CLAUDE_CONFIG_DIR")
    cache_home=$(reserve "$XDG_CACHE_HOME")
    data_home=$(reserve "${XDG_DATA_HOME:-}")
    hf_home=$(reserve "${HF_HOME:-}")
    torch_home=$(reserve "${TORCH_HOME:-}")
    copilot_home=$(reserved_override "${COPILOT_HOME:-}" .copilot)
    vllm_home=$(reserved_override "${VLLM_CACHE_ROOT:-}" .cache/vllm)
    openclaw_home=$(reserved_override "${OPENCLAW_STATE_DIR:-}" .openclaw)
    extra_homes=$copilot_home$vllm_home$openclaw_home
    ollama_path=${OLLAMA_MODELS%/}
    hub_path=${HF_HUB_CACHE%/}
    if [ "$ollama_path" = "$hub_path" ]; then
        # A shared store needs the narrower child rules even at a standard path.
        if ! override_path "$ollama_path" ""; then ollama_path= hub_path=; fi
    else
        override_path "$ollama_path" .ollama/models || ollama_path=
        override_path "$hub_path" .cache/huggingface/hub || hub_path=
        # Only a usable indirect setting can claim the same children.
        if { [ "$hub_path" = "${HF_HOME%/}/hub" ] && override_path "${HF_HOME%/}" .cache/huggingface; } ||
           { [ "$hub_path" = "${XDG_CACHE_HOME%/}/huggingface/hub" ] && override_path "${XDG_CACHE_HOME%/}" .cache; }
        then
            # The indirect rule skips an entire hub crossing a mount. Keep the
            # narrower direct rule so separate local repositories remain visible.
            if unmounted "$hub_path"; then hub_path=; fi
        fi
    fi
    ollama_models=$(reserve "$ollama_path")
    hf_hub=$(reserve "$hub_path")
    visit tmp /tmp "$@"
    visit home /root "$@"
    if unmounted /home parent && [ ! -L /home ]; then
        for home in /home/*; do
            [ "$home" = "${HOME:-}" ] || visit home "$home" "$@"
        done
    fi
    case "${HOME:-}" in ''|/root) ;; *) visit home "${HOME%/}" "$@" ;; esac
    configured .codex "${CODEX_HOME:-}" "$@"
    configured .claude "${CLAUDE_CONFIG_DIR:-}" "$@"
    configured .cache "${XDG_CACHE_HOME:-}" "$@"
    configured .local/share "${XDG_DATA_HOME:-}" "$@"
    configured .cache/huggingface "${HF_HOME:-}" "$@"
    configured .cache/torch "${TORCH_HOME:-}" "$@"
    configured .copilot "${COPILOT_HOME:-}" "$@"
    configured .cache/vllm "${VLLM_CACHE_ROOT:-}" "$@"
    configured .openclaw "${OPENCLAW_STATE_DIR:-}" "$@"
    if [ -z "$wanted" ] && unmounted /tmp parent && [ ! -L /tmp ]; then
        remaining=4096 limited=
        for group in /tmp/* /tmp/.[!.]* /tmp/..?*; do
            unmounted "$group" parent || continue
            [ ! -L "$group" ] && [ -d "$group" ] || continue
            case "$group" in
                /tmp/apptec-agent|/tmp/claude|/tmp/codex|/tmp/worktrees|/tmp/node_modules|/tmp/.venv) continue ;;
            esac
            if numbered_workspace "$group"; then visit uid "$group" "$@"; continue; fi
            if [ "$remaining" -le 0 ]; then limited=yes; continue; fi
            visit scratch "$group" "$@"
        done
        [ -z "$limited" ] || printf 'limit\0%s\0' /tmp
    fi
    [ -z "$wanted" ] || exit 42
    project_tree "$working_dir" "$@"
    for root in $project_roots; do
        [ "$root" = "$working_dir" ] || project_tree "$root" "$@"
    done
    if [ -n "$ollama_path" ]; then visit models "$ollama_path" "$@"; fi
    if [ -n "$hub_path" ] && [ "$hub_path" != "$ollama_path" ]; then visit models "$hub_path" "$@"; fi
    printf 'end\0'
    """#
}
