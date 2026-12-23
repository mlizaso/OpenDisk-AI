import CryptoKit
import Foundation

struct DockerAIService: Sendable {
    private let executable: URL
    private let timeout: Duration
    private static let numberedWorkspaces = AIRule.temporaryRules.map {
        AIRule($0.tool, .scratch, $0.relativePath, .directory, reviewOnly: true)
    }
    private static let agentScratch = AIRule("AI Agent", .scratch, "scratch", .directory, reviewOnly: true)
    private static let rules = AIRule.homeRules + AIRule.temporaryRules + numberedWorkspaces + [agentScratch]
    private static let storeMarkers = (AIRule.protectedStoreNames + AIRule.protectedDirectoryPaths)
        .joined(separator: ":")

    init(executable: URL? = nil, timeout: Duration = .seconds(60)) {
        let paths = [
            "/usr/local/bin/docker", "/opt/homebrew/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
            NSHomeDirectory() + "/.docker/bin/docker",
        ]
        self.executable = executable ?? URL(fileURLWithPath:
            paths.first(where: FileManager.default.isExecutableFile) ?? paths[0])
        self.timeout = timeout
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

    func scan(_ target: AITarget) async -> AIReport {
        do {
            let (host, output) = try await execute(target)
            return try Self.decode(output, target: target, host: host)
        } catch {
            return AIReport(target: target, warnings: [error.localizedDescription])
        }
    }

    func remove(_ item: AIItem) async throws {
        guard item.blockedReason == nil, Self.validPath(item.path), !Self.insideProtectedDirectory(item.path),
              item.fingerprint.utf8.count == 64 else { throw Failure.changed }
        do {
            let (_, result) = try await execute(item.target, item: item)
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
        AIRule.protectedDirectoryPaths.contains { path.contains("/\($0)/") }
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

    private func execute(_ target: AITarget, item: AIItem? = nil) async throws -> (String, Data) {
        guard Self.validID(target.id) else { throw Failure.invalid }
        let host = try await localHost()
        var args = ["--host", host, "exec", target.id, "/bin/sh", "-c", Self.script, "opendisk",
                    host, target.id, item?.path ?? "", item?.fingerprint ?? "", Self.storeMarkers]
        for (index, rule) in Self.rules.enumerated() {
            if item != nil && rule.reviewOnly { continue }
            let scope: String
            if Self.numberedWorkspaces.contains(rule) { scope = "uid" }
            else if rule == Self.agentScratch { scope = "scratch" }
            else { scope = index < AIRule.homeRules.count ? "home" : "tmp" }
            args += [String(index), scope, rule.relativePath, rule.layout.rawValue]
        }
        return (host, try await run(args))
    }

    // The CLI may stall on a stopped daemon. Drain the pipe without a blocking read,
    // bound memory, and stop the child on timeout, task cancellation or output overflow.
    private func run(_ arguments: [String]) async throws -> Data {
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
        var output = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= 32 * 1024 * 1024 else { throw Failure.tooLarge }
                output.append(contentsOf: buffer.prefix(count))
                continue
            }
            guard count == 0 || errno == EAGAIN || errno == EINTR else { throw Failure.invalid }
            if count == 0 && !process.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        switch process.terminationStatus {
        case 0: return output
        case 42: throw Failure.changed
        case 43: throw Failure.removal
        case 44, 126, 127: throw Failure.unsupported
        default: throw arguments.contains("exec") ? Failure.container : Failure.unavailable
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

    // All paths use NUL framing. File lists are batched so a history of thousands
    // of sessions needs only a few stat processes, and no transcript is opened.
    private static func decode(_ output: Data, target: AITarget, host: String) throws -> AIReport {
        var fields = output.split(separator: 0, omittingEmptySubsequences: false).makeIterator()
        var report = AIReport(target: target)
        var seen: Set<String> = []
        func next() throws -> String {
            guard let bytes = fields.next(), let text = String(data: bytes, encoding: .utf8)
            else { throw Failure.invalid }
            return text
        }
        func warn(_ message: String) {
            if !report.warnings.contains(message) { report.warnings.append(message) }
        }
        while true {
            try Task.checkCancellation()
            let tag = try next()
            if tag == "end" {
                guard try next().isEmpty, fields.next() == nil else { throw Failure.invalid }
                return report
            }
            if tag == "skip" {
                warn("Skipped mounted, linked, version-controlled or inaccessible locations.")
                continue
            }
            if tag == "limit" {
                warn("The temporary workspace search reached its depth or folder limit.")
                continue
            }
            let uncertain = tag.hasPrefix("?")
            guard let index = Int(uncertain ? String(tag.dropFirst()) : tag), rules.indices.contains(index),
                  let count = Int(try next()), count > 0, count <= 131072 else { throw Failure.invalid }
            let rule = rules[index]
            var paths: [String?] = []
            for _ in 0..<count {
                guard let bytes = fields.next() else { throw Failure.invalid }
                paths.append(String(data: bytes, encoding: .utf8))
            }
            let metadata = try next()
            var records = metadata.split(separator: "\n")
            let incomplete = records.last == "incomplete"
            if incomplete {
                warn("Some items could not be inspected. Check container permissions.")
                // A partial file batch cannot be paired with its paths. A single
                // aggregate still has a useful lower bound on its allocated size.
                guard rule.layout == .children || rule.layout == .directory else { continue }
                records.removeLast()
                if records.isEmpty { continue }
            }
            guard metadata.hasSuffix("\n"), !records.isEmpty,
                  rule.layout == .files ? records.count == count : count == 1 else { throw Failure.invalid }
            for (offset, path) in paths.enumerated() {
                guard let path, validPath(path) else {
                    warn("Skipped unsupported filenames or protected paths.")
                    continue
                }
                let lines = rule.layout == .files ? records[offset...offset] : records[...]
                var hash = SHA256()
                hash.update(data: Data("\(host)\0\(target.id)\0\(path)\0\(index)\0".utf8))
                var bytes: Int64 = 0, latest: Int64 = 0
                var measured = false
                var sharedFiles = Set<String>()
                var protection: String? = rule.reviewOnly ? "Review only. May contain work or recovery data." : nil
                if uncertain { protection = "Review only. Custom path could contain unrelated work." }
                if protection == nil && insideProtectedDirectory(path) {
                    protection = "Contains read-only app or recovery data"
                }
                for line in lines {
                    if line == "store" {
                        if protection == nil { protection = "Contains read-only app or recovery data" }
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
                    if !shared || sharedFiles.insert("\(fields[0]):\(fields[1])").inserted {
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
                                  fingerprint: fingerprint, protection: protection)
                if seen.insert(item.id).inserted { report.items.append(item) }
            }
        }
    }

    // The same allowlist runs for both scan and remove. The script is constant:
    // paths and rule data are positional arguments, never shell source.
    private static let script = #"""
    set -u
    export LC_ALL=C PATH=/bin:/usr/bin:/sbin:/usr/sbin
    unset CDPATH
    host=$1 id=$2 wanted=$3 expected=$4 store_markers=$5
    shift 5
    fmt='%d %i %f %h %b %s %Y %Z'
    export fmt
    for tool in stat find sha256sum; do command -v "$tool" >/dev/null || exit 44; done
    [ -r /proc/self/mountinfo ] || exit 44

    # Include bind mounts on the same device. Reject a rule if it contains a
    # mount, or lies inside one. mountinfo escapes whitespace and backslashes.
    unmounted() {
        rootSeen=
        while IFS=' ' read -r number parent device source mount rest; do
            case "$mount" in
                /) rootSeen=yes; continue ;;
                /*) ;;
                *) exit 44 ;;
            esac
            case "$mount" in *\\*) mount=$(printf '%b.' "$mount") || exit 44; mount=${mount%.} ;; esac
            case "$1/" in "$mount/"*) return 1 ;; esac
            case "$mount/" in "$1/"*) return 1 ;; esac
        done < /proc/self/mountinfo
        [ -n "$rootSeen" ] || exit 44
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
                [ -x "$parent_path" ] && [ ! -e "$parent_path/.git" ] && [ ! -L "$parent_path/.git" ] || return 1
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
            /*) (cd -P "$1" 2>/dev/null && printf '%s.' "$PWD") || printf '%s.' "$1" ;;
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
        [ -n "$wanted" ] || printf 'skip\0'
    }
    inspect_item() {
        if [ -L "$1" ]; then skipped; return; fi
        [ -e "$1" ] || return
        if contains_home "$1"; then skipped; return; fi
        printf '%s\0' "$index" 1 "$1"
        metadata "$1" 2>/dev/null || echo incomplete
        printf '\0'
    }
    visit() {
        area=$1 home=$2
        shift 2
        case "$home/" in /*/../*|*/./*|*//*|*/.git/*) return ;; /*) ;; *) return ;; esac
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
                *) [ "$scope" = "$area" ] || continue ;;
            esac
            # If this is a tool home, do not offer its children as generic scratch.
            if [ "$base" -ef "$CODEX_HOME" ] || [ "$base" -ef "$CLAUDE_CONFIG_DIR" ] ||
               [ "$base" -ef "$XDG_CACHE_HOME" ] || [ "$base" -ef "$HOME" ]; then continue; fi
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
            if ! eligible_root; then skipped; continue; fi
            [ -e "$base" ] || [ -L "$base" ] || continue
            boundary=$base
            if [ "$layout" = file ]; then
                [ -f "$base" ] && [ ! -L "$base" ] || { skipped; continue; }
                boundary=${base%/*}
            fi
            if ! physical "$boundary" || ! unmounted "$base"; then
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
                            printf "skip\0"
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
                        ' sh "$index" {} + 2>/dev/null || skipped ;;
            esac
        done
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
            if [ ! -r "$child" ] || [ ! -x "$child" ] || [ -e "$child/.git" ] || [ -L "$child/.git" ]; then
                skipped
                continue
            fi
            search_workers "$child" "$(($2 + 1))"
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
    if [ ! -L /home ]; then
        for home in /home/*; do
            [ "$home" = "${HOME:-}" ] || visit home "$home" "$@"
        done
    fi
    case "${HOME:-}" in ''|/root) ;; *) visit home "${HOME%/}" "$@" ;; esac
    configured .codex "${CODEX_HOME:-}" "$@"
    configured .claude "${CLAUDE_CONFIG_DIR:-}" "$@"
    configured .cache "${XDG_CACHE_HOME:-}" "$@"
    if [ -z "$wanted" ]; then
        remaining=4096 limited=
        for group in /tmp/* /tmp/.[!.]* /tmp/..?*; do
            [ ! -L "$group" ] && [ -d "$group" ] || continue
            case "$group" in
                /tmp/apptec-agent|/tmp/claude|/tmp/codex|/tmp/worktrees|/tmp/node_modules|/tmp/.venv) continue ;;
            esac
            case "${group%-*}" in
                /tmp/apptec-agent|/tmp/claude|/tmp/codex)
                    case "${group##*-}" in
                        ''|*[!0-9]*) ;;
                        *) visit uid "$group" "$@"; continue ;;
                    esac ;;
            esac
            if [ "$remaining" -le 0 ]; then limited=yes; continue; fi
            visit scratch "$group" "$@"
        done
        [ -z "$limited" ] || printf 'limit\0'
    fi
    [ -z "$wanted" ] || exit 42
    printf 'end\0'
    """#
}
