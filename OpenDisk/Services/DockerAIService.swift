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
    private static let homeRules = AIRule.homeRules + AIRule.projectRules
    private static let rules = homeRules + AIRule.temporaryRules + numberedWorkspaces + [agentScratch]
        + AIRule.projectCaches.map(\.rule)
    private static let protectedDirectories = AIRule.protectedDirectoryPaths
    private static let storeMarkers = (AIRule.protectedStoreNames + protectedDirectories + AIRule.projectMarkers.sorted())
        .joined(separator: ":")
    private static let projectMarkers = Set(homeRules.map { String($0.relativePath.prefix { $0 != "/" }) })
        .union(AIRule.projectMarkers).union(["scratch"]).sorted().joined(separator: ":")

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
        var inventory = Inventory(report: AIReport(target: target))
        do {
            guard Self.validID(target.id) else { throw Failure.invalid }
            let host = try await localHost()
            let inspection = try await inspect(target, host: host)
            inventory.report.coverage = inspection.mounts
            let arguments = Self.arguments(target, host: host, inspection: inspection, deep: deep)
            try await run(arguments, limit: inventoryLimit) { chunk in
                try inventory.consume(chunk, host: host)
            }
            guard inventory.ended else { throw Failure.invalid }
        } catch {
            inventory.interrupt(error)
        }
        return inventory.report
    }

    func remove(_ item: AIItem) async throws {
        guard item.blockedReason == nil, Self.validPath(item.path), !Self.insideProtectedDirectory(item.path),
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
        protectedDirectories.contains { path.contains("/\($0)/") }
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
        var inspection = Inspection(workingDirectory: Self.validPath(directory) ? directory : "")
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
        var args = ["--host", host, "exec", target.id, "/bin/sh", "-c", Self.script, "opendisk",
                    host, target.id, item?.path ?? "", item?.fingerprint ?? "", Self.storeMarkers,
                    inspection.excludedPaths, inspection.workingDirectory, Self.projectMarkers,
                    AIRule.projectMarkers.sorted().joined(separator: ":"), deep ? "deep" : "quick"]
        for (index, rule) in Self.rules.enumerated() {
            if item != nil && rule.reviewOnly { continue }
            let scope: String
            if Self.numberedWorkspaces.contains(rule) { scope = "uid" }
            else if rule == Self.agentScratch { scope = "scratch" }
            else if let cache = AIRule.projectCaches.first(where: { $0.rule == rule }) { scope = "build:" + cache.manifest }
            else { scope = index < homeRules.count ? "home" : "tmp" }
            args += [String(index), scope, rule.relativePath, rule.layout.rawValue]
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
        var seen: [String: Int] = [:]
        var ended = false
        var field = Data()
        var tag: String?
        var count = 0
        var paths: [String?] = []

        mutating func interrupt(_ error: Error) {
            let detail = error is CancellationError ? "Container scan stopped." : error.localizedDescription
            report.warnings.insert(detail, at: 0)
            let limited = error as? Failure == .timeout || error as? Failure == .tooLarge
            report.coverage.append(AICoverage(path: report.target.name, state: limited ? .limited : .unavailable,
                                              detail: detail))
            report.items = report.items.map { item in
                AIItem(target: item.target, tool: item.tool, kind: item.kind, path: item.path,
                       bytes: item.bytes, modified: item.modified, fingerprint: "",
                       protection: item.protection ?? "Incomplete container scan. Rescan before removing items.",
                       project: item.project, discovery: item.discovery, linkedBytes: item.linkedBytes)
            }
        }

        mutating func warn(_ message: String) {
            if !report.warnings.contains(message) { report.warnings.append(message) }
        }

        mutating func note(_ path: String, _ state: AICoverage.State, _ detail: String) {
            if state != .checked && state != .excluded { warn(detail) }
            if report.coverage.count < 512 {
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
                if value == "end" { ended = true } else { self.tag = value }
                return
            }
            if count == 0 {
                guard let text = String(data: field, encoding: .utf8) else { throw Failure.invalid }
                switch tag {
                case "checked": note(text, .checked, "Checked known AI storage locations.")
                case "skip": note(text, .excluded, "Skipped mounted, linked or version-controlled locations.")
                case "denied": note(text, .denied, "Some locations were inaccessible. Check container permissions.")
                case "limit": note(text, .limited, "The workspace search reached its depth or folder limit.")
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
            let uncertain = tag.hasPrefix("?")
            let project = tag.hasPrefix("!")
            guard let index = Int(uncertain || project ? String(tag.dropFirst()) : tag),
                  rules.indices.contains(index) else { throw Failure.invalid }
            let rule = rules[index]
            var records = metadata.split(separator: "\n")
            let incomplete = records.last == "incomplete"
            if incomplete {
                note(paths[0] ?? target.name, .denied, "Some items could not be inspected. Check container permissions.")
                // A partial file batch cannot be paired with its paths. A single
                // aggregate still has a useful lower bound on its allocated size.
                guard rule.layout == .children || rule.layout == .directory else { return }
                records.removeLast()
                if records.isEmpty { return }
            }
            guard metadata.hasSuffix("\n"), !records.isEmpty,
                  rule.layout == .files ? records.count == count : count == 1 else { throw Failure.invalid }
            var batch: [AIItem] = []
            for (offset, path) in paths.enumerated() {
                try Task.checkCancellation()
                guard let path, validPath(path) else {
                    warn("Skipped unsupported filenames or protected paths.")
                    continue
                }
                let lines = rule.layout == .files ? records[offset...offset] : records[...]
                var hash = SHA256()
                hash.update(data: Data("\(host)\0\(target.id)\0\(path)\0\(index)\0".utf8))
                var bytes: Int64 = 0, latest: Int64 = 0
                var measured = false
                var sharedFiles: [String: Int64] = [:]
                var protection: String? = rule.reviewOnly ? "Review only. May contain work or recovery data." : nil
                var projectName: String?
                if project {
                    protection = "Review only. Inside a project workspace."
                    let location = path + "/"
                    if let range = location.range(of: "/\(rule.relativePath)/", options: .backwards) {
                        projectName = location[..<range.lowerBound].split(separator: "/").last.map(String.init)
                    }
                }
                if uncertain { protection = "Review only. Custom path could contain unrelated work." }
                if protection == nil && insideProtectedDirectory(path) {
                    protection = "Contains read-only app or recovery data"
                }
                for line in lines {
                    if line == "store" {
                        if protection == nil { protection = "Contains protected app data or a project marker" }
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
                    measured = true
                    let type = mode & 0xf000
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
                    hash.update(data: Data("\(line)\n".utf8))
                }
                hash.update(data: Data("complete".utf8))
                if rule.relativePath == "apptec-agent" && path.hasSuffix("/worktrees") {
                    protection = "Reserved for Git worktrees"
                }
                if incomplete {
                    guard measured else { continue }
                    protection = "Some contents could not be checked"
                }
                // Never issue a removal fingerprint for a protected item.
                let fingerprint = protection == nil ? hash.finalize().map { String(format: "%02x", $0) }.joined() : ""
                let item = AIItem(target: target, tool: rule.tool, kind: rule.kind, path: path,
                                  bytes: bytes, modified: Date(timeIntervalSince1970: TimeInterval(latest)),
                                  fingerprint: fingerprint, protection: protection, project: projectName,
                                  discovery: project ? "Project workspace · \(rule.relativePath)" : nil,
                                  linkedBytes: sharedFiles)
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
    scan_mode=$1
    shift
    fmt='%d %i %f %h %b %s %Y %Z'
    export fmt
    for tool in stat find sha256sum; do command -v "$tool" >/dev/null || exit 44; done
    [ -r /proc/self/mountinfo ] || exit 44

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
                */*) set -- "$@" -o -type d -path "*/$marker" ;;
                *) set -- "$@" -o -type f -iname "$marker" ;;
            esac
        done
        shift # Drop the leading -o.
        # Emit protection markers in addition to the metadata. Even a protected
        # file needs its own size and timestamp in the inventory.
        find "$candidate" -xdev \( ! -name .git -o -exec /bin/sh -c 'echo git' \; \) \
            \( ! \( "$@" \) -o -exec /bin/sh -c 'echo store' \; \) \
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
    contains_home() {
        for reserved in "${user_home_path%.}" "${codex_home%.}" "${claude_home%.}" "${cache_home%.}"; do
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
        if [ "$area" != uid ] && contains_home "$1"; then skipped "$1"; return; fi
        printf '%s\0' "$index" 1 "$1"
        metadata "$1" 2>/dev/null || echo incomplete
        printf '\0'
    }
    numbered_workspace() {
        case "$1" in /tmp/*) workspace=${1#/tmp/} ;; *) return 1 ;; esac
        workspace=${workspace%%/*}
        case "${workspace%-*}" in apptec-agent|claude|codex) ;; *) return 1 ;; esac
        case "${workspace##*-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
    }
    visit() {
        area=$1 home=$2
        shift 2
        case "$home/" in /*/../*|*/./*|*//*|*/.git/*) return ;; /*) ;; *) return ;; esac
        # A numbered workspace has one read-only aggregate, even when it
        # contains a configured home. Never authorize a nested cleanup rule.
        if [ "$area" != uid ] && numbered_workspace "$home"; then return; fi
        if ! discovery_root "$home" || [ -L "$home" ]; then skipped "$home"; return; fi
        [ -d "$home" ] || return
        if [ ! -x "$home" ]; then denied "$home"; return; fi
        while [ "$#" -gt 0 ]; do
            index=$1 scope=$2 base="$home/$3" layout=$4 relative=$3
            shift 4
            case "$area" in
                .codex|.claude|.cache)
                    [ "$scope" = home ] && [ "${relative%%/*}" = "$area" ] || continue
                    base=$home/${relative#*/}
                    if [ "$uncertain" = yes ]; then index=?$index; fi ;;
                uid) [ "$scope" = uid ] && [ "${home%-*}" = "/tmp/$relative" ] || continue; base=$home ;;
                scratch) [ "$scope" = scratch ] || continue; base=$home ;;
                project)
                    [ -z "$wanted" ] || return
                    if [ "${scope%%:*}" = build ]; then
                        manifest=$home/${scope#*:}
                        unmounted "$manifest" parent && [ ! -L "$manifest" ] && [ -f "$manifest" ] || continue
                        marked=no instructions=$instruction_names:
                        while [ -n "$instructions" ]; do
                            instruction=${instructions%%:*}
                            instructions=${instructions#*:}
                            if unmounted "$home/$instruction" parent && [ ! -L "$home/$instruction" ] &&
                                [ -f "$home/$instruction" ]; then marked=yes; break; fi
                        done
                        [ "$marked" = yes ] || continue
                    elif [ "$scope" = scratch ]; then
                        unmounted "$home/worktrees" parent && [ ! -L "$home/worktrees" ] &&
                            [ -d "$home/worktrees" ] || continue
                    else
                        [ "$scope" = home ] || continue
                    fi
                    index=!$index ;;
                *) [ "$scope" = "$area" ] || continue ;;
            esac
            if [ "$nested_mounts" = yes ] && ! unmounted "$base"; then skipped; continue; fi
            [ -e "$base" ] || [ -L "$base" ] || continue
            if [ "$nested_mounts" = no ] && ! unmounted "$base"; then skipped; continue; fi
            # If this is a tool home, do not offer its children as generic scratch.
            if [ "$area" != uid ] && {
                [ "$base" -ef "$CODEX_HOME" ] || [ "$base" -ef "$CLAUDE_CONFIG_DIR" ] ||
                [ "$base" -ef "$XDG_CACHE_HOME" ] || [ "$base" -ef "$HOME" ]
            }; then continue; fi
            if [ -n "$wanted" ]; then
                case "$layout" in
                    children)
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
                    files) case "$wanted" in "$base"/*.jsonl) ;; *) continue ;; esac ;;
                esac
                # The outer session rule must defer to a nested home's own
                # rules. Only a matching, eligible fingerprint can remove it.
                if contains_home "$wanted"; then continue; fi
            fi
            if [ "$area" != project ] && ! eligible_root; then skipped; continue; fi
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
                search_workers "$base" 1
                continue
            fi
            case "$layout" in
                directory|file) inspect_item "$base" ;;
                children)
                    for entry in "$base"/* "$base"/.[!.]* "$base"/..?*; do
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
                    find "$base" -xdev -type d -exec /bin/sh -c '
                            [ -e "$1/.git" ] || [ -L "$1/.git" ] ||
                                [ "$1." = "$2" ] || [ "$1." = "$3" ] ||
                                [ "$1." = "$4" ] || [ "$1." = "$5" ] || exit 1
                            printf "skip\0%s\0" "$1"
                        ' sh {} "$user_home_path" "$codex_home" "$claude_home" "$cache_home" \; \
                        -prune -o -type f -name '*.jsonl' \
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
        if [ -z "$wanted" ] && [ "$area" != scratch ] && [ "$area" != uid ]; then
            printf 'checked\0%s\0' "$home"
        fi
    }
    # The top-level group has passed the physical path, Git and mount checks.
    # Descend only into real directories, skipping worktrees and measured scratch.
    search_workers() {
        remaining=$((remaining - 1))
        if [ ! -L "$1/worktrees" ] && [ -d "$1/worktrees" ] &&
           [ ! -L "$1/scratch" ] && [ -d "$1/scratch" ]; then
            if physical "$1/scratch" && unmounted "$1/scratch"; then
                inspect_item "$1/scratch"
            else
                skipped
            fi
        fi
        for child in "$1"/* "$1"/.[!.]* "$1"/..?*; do
            [ ! -L "$child" ] && [ -d "$child" ] || continue
            case "${child##*/}" in
                worktrees|.git|node_modules|.venv) continue ;;
                scratch) [ ! -d "$1/worktrees" ] || continue ;;
            esac
            case "$child." in
                "$user_home_path"|"$codex_home"|"$claude_home"|"$cache_home") continue ;;
            esac
            if [ "$2" -ge 6 ] || [ "$remaining" -le 0 ]; then limited=yes; return; fi
            if [ ! -r "$child" ] || [ ! -x "$child" ]; then denied "$child"; continue; fi
            if [ -e "$child/.git" ] || [ -L "$child/.git" ]; then
                skipped "$child"
                continue
            fi
            search_workers "$child" "$(($2 + 1))"
        done
    }
    # Only inspect exact catalog locations at the project root. This path is
    # scan-only, even for normally removable histories inside a Git checkout.
    project() {
        project_root=$1
        shift
        case "$project_root" in
            ''|/|/tmp|/tmp/*|/root|/home|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*) return ;;
            */.git|*/.git/*|*/worktrees|*/worktrees/*|*/node_modules|*/.venv) return ;;
        esac
        discovery_root "$project_root" && [ ! -L "$project_root" ] && [ -d "$project_root" ] || return
        if ! physical "$project_root"; then skipped "$project_root"; return; fi
        names=$project_markers:
        while [ -n "$names" ]; do
            probe=$project_root/${names%%:*}
            names=${names#*:}
            if [ "$nested_mounts" = yes ] && ! unmounted "$probe" parent; then continue; fi
            if [ ! -L "$probe" ] && [ -e "$probe" ]; then
                visit project "$project_root" "$@"
                return
            fi
        done
    }
    # Walk beneath fixed workspace roots only. Keep the catalog and removal
    # rules separate: nested discoveries always go through visit project.
    project_children() {
        directory=$1
        shift
        for child in "$directory"/* "$directory"/.[!.]* "$directory"/..?*; do
            case "${child##*/}" in
                .git|worktrees|node_modules|.venv|__pycache__|.build|.turbo|.pytest_cache) continue ;;
                .*) [ "$scan_mode" = deep ] || continue ;;
            esac
            # Never rediscover data inside a catalog entry as another project.
            if [ "${child##*/}" = scratch ]; then
                if unmounted "${child%/*}/worktrees" parent && [ -d "${child%/*}/worktrees" ]; then continue; fi
            else
                case ":$project_markers:" in *":${child##*/}:"*) continue ;; esac
            fi
            # A root without mounted descendants needs no mount-table read for
            # each ordinary file. The catalog rechecks every measured path.
            if [ "$root_has_mounts" = yes ] && ! unmounted "$child" parent; then skipped "$child"; continue; fi
            if [ -L "$child" ]; then skipped "$child"; continue; fi
            [ -d "$child" ] || continue
            if [ "$depth" -ge 6 ] || [ "$remaining" -le 0 ]; then limited=yes; return; fi
            remaining=$((remaining - 1))
            if [ ! -r "$child" ] || [ ! -x "$child" ]; then denied "$child"; continue; fi
            if ! physical "$child"; then skipped "$child"; continue; fi
            [ "$child" = "$working_dir" ] || project "$child" "$@"
            if [ "$scan_mode" = deep ]; then
                depth=$((depth + 1))
                project_children "$child" "$@"
                depth=$((depth - 1))
            fi
        done
    }
    # Alternate homes replace only the first component of matching tool rules.
    # Never reinterpret a whole home or system directory as a tool's state.
    configured() {
        prefix=$1 location=${2%/} user_home=${HOME:-}
        shift 2
        case "$location" in
            ''|"${user_home%/}"|/root|/home|/tmp|/var|/var/lib|/var/local|/var/tmp|/usr|/usr/local) return ;;
            /opt|/etc|/run|/srv|/mnt|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*) return ;;
            /tmp/claude-[0-9]*|/tmp/apptec-agent/*/worktrees|/tmp/apptec-agent/*/worktrees/*) return ;;
        esac
        [ "${location%/*}" != /home ] || return
        uncertain=no
        case "$prefix:${location##*/}" in
            .cache:*|.codex:.codex|.codex:codex|.codex:codex[-_\ .]*|.claude:.claude|.claude:claude|.claude:claude[-_\ .]*) ;;
            *) uncertain=yes; [ -z "$wanted" ] || return ;;
        esac
        visit "$prefix" "$location" "$@"
    }
    : "${HOME:=}" "${CODEX_HOME:=}" "${CLAUDE_CONFIG_DIR:=}" "${XDG_CACHE_HOME:=}"
    user_home_path=$(reserve "$HOME")
    codex_home=$(reserve "$CODEX_HOME")
    claude_home=$(reserve "$CLAUDE_CONFIG_DIR")
    cache_home=$(reserve "$XDG_CACHE_HOME")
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
    project "$working_dir" "$@"
    for root in /workspace /workspaces /projects; do
        if ! discovery_root "$root" || [ -L "$root" ]; then skipped "$root"; continue; fi
        root_has_mounts=$nested_mounts
        [ -d "$root" ] || continue
        if ! physical "$root"; then denied "$root"; continue; fi
        [ "$root" = "$working_dir" ] || project "$root" "$@"
        remaining=256 depth=0 limited=
        [ "$scan_mode" != deep ] || remaining=4096
        project_children "$root" "$@"
        [ -z "$limited" ] || printf 'limit\0%s\0' "$root"
    done
    printf 'end\0'
    """#
}
