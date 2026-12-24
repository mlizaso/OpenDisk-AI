import Darwin
import Foundation
import Testing
@testable import OpenDisk

// Each fixture can launch many shell utilities. Run these fixtures one at
// a time so independent scan and cancellation tests can meet their deadlines.
@Suite("Docker AI cleanup", .serialized)
struct DockerAIServiceTests {
    private static let id = String(repeating: "a", count: 64)
    private let target = AITarget(id: Self.id, name: "sample", image: "linux")

    @Test("All Linux catalog roots reach the container inventory exactly once")
    func catalogCoverage() async throws {
        let fixture = try Fixture()
        var expected: [String: AIRule] = [:]
        for (base, rules) in [("root", AIRule.homeRules + AIRule.linuxRules), ("tmp", AIRule.temporaryRules)] {
            for rule in rules {
                let suffix = switch rule.layout {
                case .file: ""
                case .files: "/year/session.jsonl"
                case .children, .directory: "/data"
                }
                let file = try fixture.write(base + "/" + rule.relativePath + suffix)
                let path = rule.layout == .directory ? file.deletingLastPathComponent().path : file.path
                expected[path] = rule
            }
        }
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(report.items.count == expected.count)
        #expect(Set(report.items.map(\.path)) == Set(expected.keys))
        for item in report.items {
            let rule = try #require(expected[item.path])
            #expect(item.tool == rule.tool && item.kind == rule.kind)
            #expect(item.bytes > 0)
            #expect((item.blockedReason != nil) == rule.reviewOnly)
        }
    }

    @Test("Linux editor workspaces report only their dedicated chat directories")
    func editorChats() async throws {
        let fixture = try Fixture()
        let server = "root/.vscode-server/data/User/workspaceStorage"
        let insiders = "home/alice/.vscode-server-insiders/data/User/workspaceStorage"
        let code = "custom user/.config/Code/User/workspaceStorage"
        let preview = "root/.config/Code - Insiders/User/workspaceStorage"
        let expected: [(String, String, AIKind)] = [
            ("\(server)/abc/chatSessions", "VS Code", .sessions),
            ("\(server)/abc/GitHub.copilot-chat/transcripts", "GitHub Copilot", .sessions),
            ("\(insiders)/def/chatEditingSessions", "VS Code", .sessions),
            ("\(code)/user id/GITHUB.COPILOT-CHAT/chat-session-resources", "GitHub Copilot", .sessions),
            ("\(preview)/ghi/github.copilot-chat/debug-logs", "GitHub Copilot", .logs),
            ("root/.config/Cursor/User/workspaceStorage/id/chatSessions", "Cursor", .sessions),
            ("root/.config/Windsurf/User/workspaceStorage/id/chatEditingSessions", "Windsurf", .sessions),
            ("root/.cursor-server/data/User/workspaceStorage/id/chatSessions", "Cursor", .sessions),
        ]
        for (folder, _, _) in expected { try fixture.write(folder + "/data") }
        for unrelated in ["abc/state.vscdb", "abc/transcripts/data", "abc/other/chatSessions/data",
                          "abc/GitHub.copilot-chat/cache/data", "abc/another.extension/debug-logs/data",
                          "abc/chatEditingSessions", "chatSessions/data"] {
            try fixture.write(server + "/" + unrelated)
        }
        let model = try fixture.write("\(server)/abc/chatSessions/weights.gguf")
        try fixture.inspect(workingDirectory: model.deletingLastPathComponent())
        try fixture.age()
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.warnings.isEmpty && report.items.count == expected.count)
        for (folder, tool, kind) in expected {
            let item = try #require(report.items.first { $0.path == fixture.root.path + "/" + folder })
            #expect(item.tool == tool && item.kind == kind && item.bytes > 0)
            #expect(item.protection != nil && item.fingerprint.isEmpty && item.discovery != nil)
            if tool != "GitHub Copilot" { #expect(item.discovery?.hasPrefix(tool + " workspace") == true) }
        }
        try fixture.script("docker", #"touch "${0%/*}/called"; exit 1"#)
        let item = try #require(report.items.first { $0.tool == "GitHub Copilot" })
        let unmarked = AIItem(target: target, tool: item.tool, kind: item.kind, path: item.path,
                              bytes: item.bytes, modified: item.modified, fingerprint: String(repeating: "a", count: 64),
                              protection: nil)
        for candidate in [item, unmarked] {
            await #expect(throws: (any Error).self) { try await fixture.service.remove(candidate) }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.path + "/called"))
    }

    @Test("Deep scans find dedicated project editor chats without repeating a home that is also WORKDIR")
    func projectEditorChats() async throws {
        let fixture = try Fixture()
        let base = "workspaces/repo/.vscode-server/data/User/workspaceStorage/id"
        let session = try fixture.write("\(base)/chatSessions/data").deletingLastPathComponent()
        let logs = try fixture.write("\(base)/GitHub.copilot-chat/debug-logs/data").deletingLastPathComponent()
        let bind = try fixture.write("\(base)/GitHub.copilot-chat/transcripts/data").deletingLastPathComponent()
        let mount = try fixture.write("\(base)/chatEditingSessions/mounted/data").deletingLastPathComponent()
        try fixture.write("\(base)/chatSessions/weights.gguf")
        try fixture.write("\(base)/state.vscdb")
        try fixture.write("\(base)/extension/transcripts/other")
        let storage = ".config/Code - Insiders/User/workspaceStorage/id/chatEditingSessions"
        let nested = try fixture.write("app/team/client/\(storage)/data").deletingLastPathComponent()
        let home = try fixture.write("custom user/\(storage)/data").deletingLastPathComponent()
        try fixture.link("app/team/linked/\(storage)", to: home)
        try fixture.mount(mount)
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent("custom user"),
                            mounts: [["bind", bind.path, ""]])
        try fixture.age()
        let quick = await fixture.service.scan(target)
        #expect(quick.items.map(\.path) == [home.path])
        let probes = try fixture.write("probes", "")
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.warnings.isEmpty && report.items.count == 4)
        #expect(Set(report.items.map(\.path)) == [home.path, session.path, logs.path, nested.path])
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        #expect(report.items.first { $0.path == session.path }?.project == "repo")
        #expect(report.items.first { $0.path == nested.path }?.project == "client")
        let copilot = try #require(report.items.first { $0.path == logs.path })
        #expect(copilot.kind == .logs && copilot.tool == "GitHub Copilot" && copilot.project == "repo")
        for excluded in [bind, mount.deletingLastPathComponent()] {
            #expect(report.coverage.contains { $0.path == excluded.path && $0.state == .excluded })
        }
        let checks = try String(contentsOf: probes, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(checks.filter { $0 == home.path }.count == 1)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(copilot) }
    }

    @Test("Global editor matches exclude unrelated extension data and guard copied task folders")
    func editorTasks() async throws {
        let fixture = try Fixture()
        let base = ".config/Code/User/globalStorage"
        let tasks = "saoudrizwan.claude-dev/tasks"
        let cline = try fixture.write("root/\(base)/\(tasks)/task/messages.json").deletingLastPathComponent()
        let server = "projects/repo/.cursor-server/data/User/globalStorage"
        let roo = try fixture.write("\(server)/rooveterinaryinc.roo-cline/tasks/chat/messages").deletingLastPathComponent()
        let copied = try fixture.write("tmp/codex/work/\(base)/\(tasks)/backup/messages")
        try fixture.write("\(server)/other.extension/tasks/unknown.json")
        try fixture.write("root/\(base)/saoudrizwan.claude-dev/settings/preferences")
        try fixture.write("root/\(base)/state.vscdb")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(Set(report.items.map(\.path)) == [cline.path, roo.path, fixture.root.path + "/tmp/codex/work"])
        #expect(report.items.first { $0.path == cline.path }?.tool == "Cline")
        let task = try #require(report.items.first { $0.path == roo.path })
        #expect(task.tool == "Roo Code" && task.project == "repo")
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        #expect(FileManager.default.fileExists(atPath: copied.path))
    }

    @Test("A project editor limit leaves the enclosing workspace open for later projects and model files")
    func projectEditorLimit() async throws {
        let fixture = try Fixture()
        try fixture.write("editor-limit")
        let base = "workspaces/first/.vscode-server-insiders/data/User/workspaceStorage"
        let session = try fixture.write("\(base)/a/chatSessions/data").deletingLastPathComponent()
        try fixture.write("\(base)/b/chatSessions/data")
        let model = try fixture.write("workspaces/last/weights.gguf")
        let history = try fixture.write("workspaces/last/.codex/history.jsonl")
        try fixture.write("custom user/.git/config")
        let home = try fixture.write("custom user/.vscode-server/data/User/workspaceStorage/id/chatSessions/data")
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent("custom user"))
        let report = await fixture.service.scan(target, deep: true)
        #expect(Set(report.items.map(\.path)) == [session.path, model.path, history.path, home.deletingLastPathComponent().path])
        #expect(report.warnings.count == 1 && !AIHistory.complete(report))
        #expect(report.coverage.contains { $0.path.hasSuffix("/" + base) && $0.state == .limited })
        #expect(report.coverage.contains { $0.path.hasSuffix("/workspaces") && $0.state == .checked })
    }

    @Test("Mounted or linked editor data leaves adjacent local chats visible")
    func editorChatBoundaries() async throws {
        let fixture = try Fixture()
        let storage = ".config/Code - Insiders/User/workspaceStorage"
        let base = "root/\(storage)"
        let local = try fixture.write("\(base)/one/chatEditingSessions/data").deletingLastPathComponent()
        let chat = "\(base)/one/GitHub.copilot-chat"
        let logs = try fixture.write(chat + "/debug-logs/data").deletingLastPathComponent()
        let nested = try fixture.write("\(base)/one/chatSessions/mount/data").deletingLastPathComponent()
        let bound = try fixture.write(chat + "/transcripts/data").deletingLastPathComponent()
        let volume = try fixture.write("\(base)/two/chatSessions/data").deletingLastPathComponent().deletingLastPathComponent()
        try fixture.mount(nested)
        try fixture.inspect(mounts: [["bind", bound.path, ""], ["volume", volume.path, "shared"]])
        let workspace = local.deletingLastPathComponent()
        try fixture.link("\(base)/alias", to: workspace)
        try fixture.link("\(base)/three/chatSessions", to: local)
        try fixture.link("\(base)/three/github.copilot-chat", to: logs.deletingLastPathComponent())
        try fixture.link("home/bob/\(storage)", to: workspace.deletingLastPathComponent())
        let scratch = try fixture.write("tmp/codex/copy/\(storage)/one/chatSessions/data")
        try fixture.age()
        let report = await fixture.service.scan(target)
        let copy = fixture.root.path + "/tmp/codex/copy"
        #expect(report.items.count == 3 && Set(report.items.map(\.path)) == [local.path, logs.path, copy])
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        #expect(FileManager.default.fileExists(atPath: scratch.path))
        for excluded in [nested.deletingLastPathComponent(), bound, volume, workspace.deletingLastPathComponent().appendingPathComponent("alias")] {
            #expect(report.coverage.filter { $0.path == excluded.path && $0.state == .excluded }.count == 1)
        }
    }

    @Test("Editor limits and changed directory types leave other storage roots visible")
    func editorChatLimits() async throws {
        let fixture = try Fixture()
        try fixture.write("editor-limit")
        let storage = "root/.vscode-server/data/User/workspaceStorage"
        let first = try fixture.write("\(storage)/a/chatSessions/data").deletingLastPathComponent()
        try fixture.write("\(storage)/b/chatSessions/data")
        let other = "root/.config/Code/User/workspaceStorage/c"
        let local = try fixture.write("\(other)/chatSessions/data").deletingLastPathComponent()
        let changed = try fixture.write("\(other)/chatEditingSessions/data").deletingLastPathComponent()
        try fixture.script("bin/stat", #"""
            case "$3" in */chatEditingSessions) echo '1 2 a1ff 1 8 42 1600000000 1600000000'; exit 0 ;; esac
            shift 2
            exec /usr/bin/stat -f '%d %i %Xp %l %b %z %m %c' "$@"
            """#)
        let report = await fixture.service.scan(target)
        #expect(Set(report.items.map(\.path)) == [first.path, local.path])
        #expect(report.coverage.contains { $0.path.hasSuffix("/" + storage) && $0.state == .limited })
        #expect(report.coverage.contains { $0.path == changed.path && $0.state == .limited })
        #expect(!AIHistory.complete(report))
    }

    @Test("OpenClaw scans each session folder once and only the dedicated database files")
    func openClawStores() async throws {
        let fixture = try Fixture()
        let root = "custom user/.openclaw/agents/main"
        let database = "\(root)/agent/openclaw-agent.sqlite"
        let sessions = try fixture.write("\(root)/sessions/chat.jsonl").deletingLastPathComponent()
        let files = try ["", "-wal", "-shm", "-journal"].map { try fixture.write(database + $0).path }
        let repo = "workspaces/repo/.openclaw/agents/research"
        let project = try fixture.write("\(repo)/sessions/session.jsonl").deletingLastPathComponent()
        let journal = try fixture.write("\(repo)/agent/openclaw-agent.sqlite-wal")
        let deep = try fixture.write("app/team/.copy/.openclaw/agents/work/sessions/chat").deletingLastPathComponent()
        try fixture.write("workspaces/repo/.git/config")
        try fixture.write("\(repo)/sessions/embedded.gguf")
        try fixture.write("\(repo)/agent/unrelated.safetensors")
        try fixture.write("\(repo)/agent/auth-profiles.json")
        try fixture.write("\(repo)/config/.codex/history.jsonl")
        try fixture.write("\(root)/openclaw-agent.sqlite")
        try fixture.write(database + "-backup")
        try fixture.write("\(root)/other/sessions/chat")
        try fixture.write("root/.openclaw/agents/.git/sessions/ignored")
        try fixture.write("projects/unrelated/agent/openclaw-agent.sqlite")
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent("custom user"))
        try fixture.age()
        var expected = Set(files + [sessions.path, project.path, journal.path])
        for extended in [false, true] {
            if extended { expected.insert(deep.path) }
            let watched = try fixture.write("find-roots", "")
            let report = await fixture.service.scan(target, deep: extended)
            #expect(report.warnings.isEmpty && report.items.count == expected.count)
            #expect(Set(report.items.map(\.path)) == expected)
            #expect(report.items.allSatisfy {
                $0.tool == "OpenClaw" && $0.kind == .sessions && $0.bytes > 0 &&
                    $0.protection != nil && $0.fingerprint.isEmpty
            })
            let entry = try #require(report.items.first { $0.path == journal.path })
            #expect(entry.project == "repo" && entry.discovery?.contains("research") == true)
            let probes = try String(contentsOf: watched, encoding: .utf8).split(separator: "\n").map(String.init)
            let folders = [sessions.path, project.path] + (extended ? [deep.path] : [])
            #expect(probes.sorted() == folders.sorted())
            await #expect(throws: (any Error).self) { try await fixture.service.remove(entry) }
        }
    }

    @Test("OpenClaw excludes mounted and linked stores without hiding an agent's local siblings")
    func openClawBoundaries() async throws {
        let fixture = try Fixture()
        let root = "root/.openclaw/agents"
        let first = "\(root)/first"
        let name = "agent/openclaw-agent.sqlite"
        let live = try fixture.write("\(first)/sessions/mounted/remote").deletingLastPathComponent()
        let local = try fixture.write("\(first)/\(name)")
        let bound = try fixture.write("\(first)/\(name)-wal")
        let journal = try fixture.write("\(first)/\(name)-journal")
        try fixture.link("\(first)/\(name)-shm", to: journal)
        let second = try fixture.write("\(root)/second/sessions/data").deletingLastPathComponent()
        let config = try fixture.write("\(root)/second/\(name)").deletingLastPathComponent()
        let volume = try fixture.write("\(root)/third/sessions/data").deletingLastPathComponent().deletingLastPathComponent()
        try fixture.link("\(root)/alias", to: second.deletingLastPathComponent())
        try fixture.link("\(root)/links/agent", to: local.deletingLastPathComponent())
        try fixture.link("\(root)/links/sessions", to: second)
        try fixture.link("home/sam/.openclaw", to: fixture.root.appendingPathComponent("root/.openclaw"))
        try fixture.write("\(root)/wrong/sessions")
        try fixture.write("\(root)/wrong/\(name)/data")
        try fixture.mount(live)
        try fixture.inspect(workingDirectory: second, mounts: [
            ["bind", bound.path, ""], ["tmpfs", config.path, ""], ["volume", volume.path, "external"]
        ])
        let watched = try fixture.write("find-roots", "")
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.warnings.isEmpty && Set(report.items.map(\.path)) == [local.path, journal.path, second.path])
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        for excluded in [live.deletingLastPathComponent(), bound, config, volume, second] {
            #expect(report.coverage.filter { $0.state == .excluded && $0.path == excluded.path }.count == 1)
        }
        let roots = try String(contentsOf: watched, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(roots == [second.path])
    }

    @Test("Agent limits and changed database types preserve other project measurements")
    func openClawLimits() async throws {
        let fixture = try Fixture()
        try fixture.write("agent-limit")
        let root = "workspaces/a/.openclaw/agents"
        let first = try fixture.write("\(root)/a/sessions/chat").deletingLastPathComponent()
        try fixture.write("\(root)/b/sessions/ignored")
        let model = try fixture.write("workspaces/z.gguf")
        let changed = try fixture.write("root/.openclaw/agents/main/agent/openclaw-agent.sqlite")
        let local = try fixture.write("root/.openclaw/agents/main/sessions/chat").deletingLastPathComponent()
        try fixture.script("bin/stat", #"""
            case "$3" in */agent/openclaw-agent.sqlite) echo '1 2 a1ff 1 8 42 1600000000 1600000000'; exit 0 ;; esac
            shift 2
            exec /usr/bin/stat -f '%d %i %Xp %l %b %z %m %c' "$@"
            """#)
        let report = await fixture.service.scan(target, deep: true)
        #expect(!AIHistory.complete(report))
        #expect(Set(report.items.map(\.path)) == [first.path, model.path, local.path])
        #expect(report.coverage.contains { $0.path == changed.path && $0.state == .limited })
        #expect(report.coverage.contains { $0.path.hasSuffix("/" + root) && $0.state == .limited })
        #expect(report.coverage.contains { $0.path.hasSuffix("/workspaces") && $0.state == .checked })
    }

    @Test("Nested OpenClaw agents protect scratch and transcripts without classifying unrelated folders")
    func openClawProtection() async throws {
        let fixture = try Fixture()
        let job = try fixture.write("tmp/codex/job/output").deletingLastPathComponent()
        try fixture.age()
        let before = await fixture.service.scan(target)
        let stale = try #require(before.items.first)
        #expect(stale.blockedReason == nil)
        let store = try fixture.write("tmp/codex/job/.openclaw/agents/main/agent/openclaw-agent.sqlite")
        let chat = try fixture.write("root/.codex/sessions/saved/.openclaw/agents/local/sessions/chat.jsonl")
        try fixture.write("tmp/codex/other/agents/main/data")
        try fixture.age()
        let report = await fixture.service.scan(target)
        let protected = report.items.filter { $0.protection != nil && $0.fingerprint.isEmpty }
        #expect(Set(protected.map(\.path)) == [job.path, chat.path])
        #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [fixture.root.path + "/tmp/codex/other"])
        await #expect(throws: (any Error).self) { try await fixture.service.remove(stale) }
        #expect(FileManager.default.fileExists(atPath: store.path))
    }

    @Test("Discovery pins local sockets and returns full running IDs")
    func discovery() async throws {
        let fixture = try Fixture()
        let targets = try await fixture.service.containers()
        #expect(targets == [target])
        try fixture.write("endpoint", "tcp://remote:1234\n")
        await #expect(throws: (any Error).self) { try await fixture.service.containers() }
        let invalid = AITarget(id: "--privileged", name: "test", image: nil)
        let report = await fixture.service.scan(invalid)
        #expect(!report.warnings.isEmpty)
    }

    @Test("CLI diagnostics stay separate from discovery, scan and removal responses")
    func diagnostics() async throws {
        let fixture = try Fixture()
        try fixture.write("diagnostics")
        let history = try fixture.write("root/.codex/history.jsonl")
        try fixture.age()
        let targets = try await fixture.service.containers()
        #expect(targets == [target])
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        let item = try #require(report.items.first { $0.path == history.path })
        try await fixture.service.remove(item)
        #expect(!FileManager.default.fileExists(atPath: history.path))
    }

    @Test("An image without sha256sum still reports measurements and rejects current and stale removal requests")
    func readOnlyInventory() async throws {
        let fixture = try Fixture()
        let file = try fixture.write("root/.codex/history.jsonl")
        let folder = try fixture.write("tmp/codex/job/output").deletingLastPathComponent()
        let project = try fixture.write("workspaces/app/.claude/history.jsonl")
        try fixture.age()
        let before = await fixture.service.scan(target)
        let original = try #require(before.items.first { $0.path == file.path })
        #expect(original.blockedReason == nil)
        try fixture.write("no-checksum")
        let report = await fixture.service.scan(target, deep: true)
        #expect(AIHistory.complete(report) && report.items.totalBytes == before.items.totalBytes)
        #expect(Set(report.items.map(\.path)) == [file.path, folder.path, project.path])
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        let current = try #require(report.items.first { $0.path == file.path })
        #expect(current.protection?.contains("sha256sum") == true)
        let section = try #require(AICoverageSection(target: target, report: report, filter: .all, query: "sha256sum"))
        #expect(section.rows.count == 1 && section.rows.first?.state == .checked)
        for item in [original, current] {
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Retrying one container clears stale choices and preserves unrelated selections")
    @MainActor
    func retryContainer() async throws {
        let fixture = try Fixture()
        let history = "root/.codex/history.jsonl"
        try fixture.write(history)
        let sibling = try fixture.write("root/.claude/history.jsonl")
        let local = try fixture.write("mac/.codex/history.jsonl")
        try fixture.age()
        let mac = MacAIService(home: fixture.root.appendingPathComponent("mac").path, temporaryDirectories: []) {
            _ in Issue.record("Unexpected Mac cleanup")
        }
        let workspace = AIWorkspace(mac: mac, docker: fixture.service)
        func waitForScan() async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while workspace.busy && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!workspace.busy)
        }
        workspace.start()
        try await waitForScan()
        workspace.select(workspace.allItems, enabled: true)
        let before = workspace.chosen
        try #require(before.count == 3)
        let checked = workspace.checkedAt[.mac]
        let changed = try fixture.write(history, "changed since review")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: changed.path)
        workspace.retry(target)
        try await waitForScan()
        #expect(workspace.checkedAt[.mac] == checked)
        #expect(workspace.allItems.allSatisfy { $0.blockedReason == nil })
        #expect(Set(workspace.chosen.map(\.path)) == [local.path, sibling.path])
        workspace.select(before, enabled: true)
        #expect(workspace.chosen.count == 2)
        let container = workspace.reports[target]
        let dockerChecked = workspace.checkedAt[target]
        workspace.select(workspace.allItems.filter { $0.target == .mac }, enabled: false)
        let added = try fixture.write("mac/.claude/history.jsonl")
        workspace.retry(.mac)
        try await waitForScan()
        #expect(workspace.reports[.mac]?.items.contains { $0.path == added.path } == true)
        #expect(workspace.checkedAt[.mac] != checked)
        #expect(workspace.checkedAt[target] == dockerChecked && workspace.reports[target] == container)
        #expect(workspace.chosen.map(\.path) == [sibling.path])
    }

    @Test("Docker bind and volume destinations stay outside inventory and stale removals")
    func inspectedMounts() async throws {
        let fixture = try Fixture()
        let history = try fixture.write("root/.codex/history.jsonl")
        let volume = try fixture.write("custom user/.claude/projects/team/chat.jsonl")
        let nested = try fixture.write("root/.ollama/models/folder:with\\slash/data")
        let unrelated = try fixture.write("root/.aider.input.history")
        try fixture.age()
        let before = await fixture.service.scan(target)
        let original = try #require(before.items.first { $0.path == history.path })
        let bind = history.deletingLastPathComponent().path
        let destination = volume.deletingLastPathComponent().path
        try fixture.inspect(mounts: [
            ["bind", bind, ""],
            ["volume", destination, "shared-conversations"],
            ["bind", nested.deletingLastPathComponent().path, ""],
        ])
        try fixture.write("guard-mounts")
        let report = await fixture.service.scan(target)
        #expect(report.items.map(\.path) == [unrelated.path])
        #expect(report.coverage.contains { $0.path == bind && $0.state == .excluded && $0.detail.contains("Bind") })
        #expect(report.coverage.contains {
            $0.path == destination && $0.state == .excluded && $0.detail.contains("shared-conversations")
        })
        await #expect(throws: (any Error).self) { try await fixture.service.remove(original) }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("mount-read").path))
        for file in [history, volume, nested] { #expect(FileManager.default.fileExists(atPath: file.path)) }
    }

    @Test("Shared inodes count once per target and keep both inventory rows protected")
    func sharedStorage() async throws {
        let fixture = try Fixture()
        let file = try fixture.write("root/.codex/log/original", String(repeating: "x", count: 4096))
        try FileManager.default.linkItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("link"))
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.count == 2)
        #expect(report.items.allSatisfy { $0.protection != nil && $0.bytes > 0 })
        #expect(report.items.totalBytes == report.items.first?.bytes)
        let mac = MacAIService(home: fixture.root.appendingPathComponent("root").path, temporaryDirectories: []) {
            _ in Issue.record("Unexpected removal")
        }
        let local = await mac.scan()
        #expect(local.items.totalBytes == report.items.totalBytes)
        #expect((local.items + report.items).totalBytes == 2 * report.items.totalBytes)
    }

    @Test("Mounts under one child leave separate local items visible for review only")
    func mountedStoreSiblings() async throws {
        let fixture = try Fixture()
        let scratch = try fixture.write("root/.codex/tmp/local/run").deletingLastPathComponent()
        let volume = try fixture.write("root/.codex/tmp/mounted/volume/data").deletingLastPathComponent()
        let model = try fixture.write("root/.cache/huggingface/hub/models--local/weight").deletingLastPathComponent()
        let bind = try fixture.write("root/.cache/huggingface/hub/models--remote/weight").deletingLastPathComponent()
        let project = try fixture.write("workspaces/app/.claude/debug/local.log")
        let log = try fixture.write("workspaces/app/.claude/debug/mounted.log")
        try fixture.age()
        let before = await fixture.service.scan(target)
        let original = try #require(before.items.first { $0.path == scratch.path })
        #expect(original.blockedReason == nil)
        try fixture.mount(volume)
        try fixture.inspect(mounts: [["bind", bind.path, ""], ["volume", log.path, "logs"]])
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty)
            #expect(Set(report.items.map(\.path)) == [scratch.path, model.path, project.path])
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
            for skipped in [volume.deletingLastPathComponent(), bind, log] {
                #expect(report.coverage.filter { $0.path == skipped.path && $0.state == .excluded }.count == 1)
            }
        }
        await #expect(throws: (any Error).self) { try await fixture.service.remove(original) }
        #expect(FileManager.default.fileExists(atPath: scratch.path))
    }

    @Test("Mounted transcripts exclude the entire overlapping branch without hiding local sessions")
    func mountedSessionSiblings() async throws {
        let fixture = try Fixture()
        let sessions = "root/.codex/sessions"
        let projects = "app/repo/.claude/projects"
        let outputs = "\(projects)/local/01234567-89ab-cdef-0123-456789abcdef/tool-results"
        let checkout = "projects/repo/.codex/archived_sessions"
        let chat = try fixture.write("\(sessions)/year/chat.jsonl")
        let weights = try fixture.write("\(sessions)/year/weights.gguf")
        let mounted = try fixture.write("\(sessions)/other/mounted/private.jsonl").deletingLastPathComponent()
        let direct = try fixture.write("\(sessions)/mounted.jsonl")
        try fixture.write("\(sessions)/other/same-branch.jsonl")
        try fixture.write("\(sessions)/versioned/.git/config")
        try fixture.write("\(sessions)/versioned/ignored.jsonl")
        try fixture.link("\(sessions)/alias", to: mounted)
        let transcript = try fixture.write("\(projects)/local/session.jsonl")
        let result = try fixture.write("\(outputs)/response.jsonl").deletingLastPathComponent()
        let remote = try fixture.write("\(projects)/shared/private.jsonl").deletingLastPathComponent()
        let shared = try fixture.write("\(checkout)/shared/private.jsonl").deletingLastPathComponent()
        try fixture.write("\(checkout)/.git/config")
        try fixture.write("\(checkout)/versioned.jsonl")
        // Exercise multiple find batches and the hidden-name pass.
        var expected = Set([chat.path, transcript.path, result.path])
        for index in 0...16 { expected.insert(try fixture.write("\(sessions)/\(index).jsonl").path) }
        expected.insert(try fixture.write("\(sessions)/.hidden.jsonl").path)
        try fixture.age()
        let before = await fixture.service.scan(target)
        let original = try #require(before.items.first { $0.path == chat.path })
        #expect(original.blockedReason == nil)
        try fixture.mount(mounted)
        try fixture.inspect(mounts: [["volume", remote.path, "sessions"], ["bind", direct.path, ""],
                                     ["tmpfs", shared.path, ""]])
        let watched = try fixture.write("find-roots", "")
        for deep in [false, true] {
            if deep { expected.insert(weights.path) }
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty && report.items.count == expected.count)
            #expect(Set(report.items.map(\.path)) == expected)
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
            for skipped in [mounted.deletingLastPathComponent(), direct, remote, shared] {
                #expect(report.coverage.filter { $0.path == skipped.path && $0.state == .excluded }.count == 1)
            }
        }
        await #expect(throws: (any Error).self) { try await fixture.service.remove(original) }
        #expect(FileManager.default.fileExists(atPath: chat.path))
        let probes = try String(contentsOf: watched, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(probes.contains(chat.deletingLastPathComponent().path))
        for root in [sessions, projects, checkout] {
            #expect(!probes.contains(fixture.root.appendingPathComponent(root).path))
        }
        for branch in [mounted.deletingLastPathComponent(), direct, remote, shared,
                       fixture.root.appendingPathComponent("\(sessions)/alias")] {
            #expect(!probes.contains { $0 == branch.path || $0.hasPrefix(branch.path + "/") })
        }
    }

    @Test("A mixed store entry limit preserves completed measurements and the enclosing workspace")
    func mixedStoreLimit() async throws {
        let fixture = try Fixture()
        try fixture.write("store-limit")
        let files = "app/repo/.codex/sessions"
        let logs = "app/repo/.codex/log"
        var expected = Set<String>()
        var mounts: [[String]] = []
        for base in [files, logs] {
            expected.insert(try fixture.write("\(base)/a.jsonl").path)
            try fixture.write("\(base)/b.jsonl")
            let shared = try fixture.write("\(base)/mounted/file").deletingLastPathComponent()
            mounts.append(["bind", shared.path, ""])
        }
        try fixture.inspect(mounts: mounts)
        expected.insert(try fixture.write("app/z.gguf").path)
        let report = await fixture.service.scan(target, deep: true)
        #expect(Set(report.items.map(\.path)) == expected)
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        let limited = report.coverage.filter { $0.state == .limited }
        #expect(Set(limited.map(\.path)) == [fixture.root.path + "/" + files, fixture.root.path + "/" + logs])
        #expect(report.warnings.count == 1 && !AIHistory.complete(report))
        #expect(report.coverage.contains { $0.path.hasSuffix("/app") && $0.state == .checked })
    }

    @Test("Project roots match only known artifacts and never authorize removal")
    func projectWorkspaces() async throws {
        let fixture = try Fixture()
        try fixture.write("workspaces/ivy/.git")
        try fixture.write("workspaces/ivy/AGENTS.md")
        try fixture.write("workspaces/ivy/Package.swift")
        let cache = try fixture.write("workspaces/ivy/.build/build.db")
        try fixture.write("workspaces/ivy/.turbo/untagged")
        try fixture.write("workspaces/other/Package.swift")
        try fixture.write("workspaces/other/.build/build.db")
        try fixture.write("workspaces/ivy/.codex/auth.json")
        try fixture.write("workspaces/ivy/.cursor/rules/guide.mdc")
        let aider = try fixture.write("workspaces/ivy/.aider.chat.history.md")
        let session = try fixture.write("workspaces/ivy/.codex/sessions/year/chat.jsonl")
        let cursor = try fixture.write("workspaces/ivy/.cursor/projects/demo/file")
        let scratch = try fixture.write("projects/solar/scratch/output")
        try fixture.write("projects/solar/worktrees/source")
        try fixture.write("projects/random/scratch/unrelated")
        let custom = try fixture.write("build/acme/.claude/history.jsonl")
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent("build/acme"))
        try fixture.write("workspaces/mounted/.aider.chat.history.md")
        try fixture.mount(fixture.root.appendingPathComponent("workspaces/mounted"))
        try fixture.link("workspaces/alias", to: fixture.root.appendingPathComponent("workspaces/ivy"))
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(Set(report.items.map(\.path)) == [
            aider.path, session.path, cursor.deletingLastPathComponent().path, cache.deletingLastPathComponent().path,
            scratch.deletingLastPathComponent().path, custom.path,
        ])
        #expect(Set(report.items.compactMap(\.project)) == ["ivy", "solar", "acme"])
        #expect(report.coverage.contains { $0.path.hasSuffix("/workspaces/ivy") && $0.state == .checked })
        for item in report.items {
            #expect(item.protection != nil && item.fingerprint.isEmpty && item.discovery != nil)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
    }

    @Test("Deep scan finds hidden and nested projects without entering mounts, links or measured artifacts")
    func deepProjects() async throws {
        let fixture = try Fixture()
        let direct = try fixture.write("workspaces/z-direct/.codex/log/first")
        // Ordinary files cannot use up the 256-directory quick scan budget.
        for index in 0..<260 { try fixture.write("workspaces/file-\(index)") }
        let session = try fixture.write("workspaces/team/repo/.codex/sessions/year/chat.jsonl")
        let hidden = try fixture.write("projects/.hidden/other/.aider.chat.history.md")
        let namedScratch = try fixture.write("projects/scratch/repo/.codex/log/log")
        let deep = try fixture.write("workspace/a/b/c/d/e/f/.claude/history.jsonl")
        let aggregate = try fixture.write("workspaces/team/repo/.codex/tmp/job/.aider.chat.history.md")
        try fixture.write("workspaces/team/repo/.git/config")
        try fixture.write("workspaces/team/node_modules/lib/.codex/log/test")
        try fixture.write("workspaces/team/mounted/inner/.codex/log/test")
        try fixture.write("workspaces/team/bind/.codex/log/test")
        try fixture.write("elsewhere/repo/.codex/log/test")
        try fixture.link("workspaces/team/alias", to: fixture.root.appendingPathComponent("elsewhere"))
        try fixture.mount(fixture.root.appendingPathComponent("workspaces/team/mounted"))
        let bind = fixture.root.appendingPathComponent("workspaces/team/bind").path
        try fixture.inspect(mounts: [["bind", bind, ""]])
        try fixture.age()
        let quick = await fixture.service.scan(target)
        #expect(quick.items.map(\.path) == [direct.path])
        #expect(quick.warnings.isEmpty)
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.warnings.isEmpty)
        #expect(Set(report.items.map(\.path)) == [direct.path, session.path, hidden.path, deep.path, namedScratch.path,
                                                 aggregate.deletingLastPathComponent().path])
        #expect(report.items.count == 6)
        #expect(report.items.allSatisfy { $0.fingerprint.isEmpty && $0.protection != nil })
        #expect(report.coverage.contains { $0.path.hasSuffix("/team/mounted") && $0.state == .excluded })
        let item = try #require(report.items.first { $0.path == session.path })
        #expect(item.project == "repo")
        await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        #expect(FileManager.default.fileExists(atPath: session.path))
    }

    @Test("Deep project scans recognize renamed homes and exact database filenames as read-only")
    func renamedHomes() async throws {
        let fixture = try Fixture()
        let codex = "workspaces/team/.backup"
        let claude = "app/assistant data"
        let output = "\(claude)/projects/repo/01234567-89ab-cdef-0123-456789abcdef/tool-results"
        let expected = [
            try fixture.write("\(codex)/state_5.sqlite-wal"),
            try fixture.write("\(codex)/archived_sessions/run/messages.jsonl"),
            try fixture.write("\(codex)/history.jsonl"),
            try fixture.write("\(codex)/log/events"),
            try fixture.write("\(codex)/tmp/job/weights.gguf").deletingLastPathComponent(),
            try fixture.write("\(claude)/history.jsonl"),
            try fixture.write("\(claude)/projects/repo/session.jsonl"),
            try fixture.write("\(output)/output.jsonl").deletingLastPathComponent(),
            try fixture.write("\(claude)/file-history/restore/data").deletingLastPathComponent(),
            try fixture.write("\(claude)/debug/event"),
            try fixture.write("src/export/opencode.db-journal"),
            try fixture.write("code/client/logs_2.sqlite"),
            try fixture.write("\(codex)/another/.claude/history.jsonl"),
        ]
        try fixture.write("\(codex)/tmp/job/.codex/log/already-counted")
        try fixture.write("\(claude)/file-history/restore/model.safetensors")
        try fixture.write("\(claude)/.git/config")
        try fixture.write("\(codex)/auth.json")
        try fixture.write("\(claude)/settings.json")
        try fixture.write("src/export/other.db")
        try fixture.write("src/export/session-store.db")
        try fixture.write("src/export/session-store.db-wal")
        try fixture.write("src/export/opencode.db-backup")
        try fixture.write("code/client/history.jsonl")
        try fixture.write("code/client/log/unrelated")
        try fixture.age()
        let quick = await fixture.service.scan(target)
        #expect(quick.items.isEmpty && quick.warnings.isEmpty)
        for work in [nil, fixture.root.appendingPathComponent("\(codex)/tmp/job")] {
            try fixture.inspect(workingDirectory: work)
            let report = await fixture.service.scan(target, deep: true)
            #expect(report.warnings.isEmpty)
            #expect(Set(report.items.map(\.path)) == Set(expected.map(\.path)))
            #expect(report.items.count == expected.count)
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty && $0.discovery != nil })
            let copied = try #require(report.items.first { $0.path.hasSuffix("/.backup/history.jsonl") })
            #expect(copied.tool == "Codex" && copied.project == ".backup")
            let backup = try #require(report.items.first { $0.path.hasSuffix("/file-history/restore") })
            #expect(backup.tool == "Claude Code" && backup.project == "assistant data")
            let database = try #require(report.items.first { $0.path.hasSuffix("opencode.db-journal") })
            #expect(database.tool == "OpenCode" && database.project == "export")
            await #expect(throws: (any Error).self) { try await fixture.service.remove(copied) }
        }
    }

    @Test("A linked, incomplete or mounted layout cannot claim unrelated project files")
    func renamedHomeBoundaries() async throws {
        let fixture = try Fixture()
        let db = try fixture.write("projects/db/state_5.sqlite")
        let sessions = try fixture.write("projects/sessions/sessions/chat.jsonl").deletingLastPathComponent()
        try fixture.link("projects/db/sessions", to: sessions)
        try fixture.link("projects/sessions/state_5.sqlite", to: db)
        let remote = try fixture.write("projects/mounted/logs_2.sqlite")
        try fixture.write("projects/mounted/sessions/private.jsonl")
        try fixture.write("projects/partial/history.jsonl")
        try fixture.write("projects/partial/projects/repo/private.jsonl")
        let history = try fixture.write("projects/linked/file-history/contents").deletingLastPathComponent()
        try fixture.link("projects/partial/file-history", to: history)
        try fixture.write("projects/remote/history.jsonl")
        try fixture.write("projects/remote/projects/repo/private.jsonl")
        let shared = try fixture.write("projects/remote/file-history/contents").deletingLastPathComponent()
        try fixture.mount(remote)
        try fixture.inspect(mounts: [["bind", shared.path, ""]])
        for folder in ["db", "sessions", "mounted", "partial", "linked", "remote"] {
            try fixture.write("projects/\(folder)/log/unrelated")
            try fixture.write("projects/\(folder)/debug/unrelated")
        }
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.warnings.isEmpty && report.items.map(\.path) == [db.path])
        #expect(report.items.first?.protection != nil && report.items.first?.fingerprint.isEmpty == true)
        #expect(report.coverage.contains { $0.path == remote.path && $0.state == .excluded })
    }

    @Test("Deep scan discovers standalone model files once and never dispatches their removal")
    func standaloneModels() async throws {
        let fixture = try Fixture()
        let work = fixture.root.appendingPathComponent("build/my team")
        let local = try fixture.write("build/my team/checkpoint.SaFeTeNsOrS")
        let model = try fixture.write("app/team/repo/weights.GGUF")
        let linked = fixture.root.appendingPathComponent("app/team/repo/.copy.gguf")
        try FileManager.default.linkItem(at: model, to: linked)
        let history = try fixture.write("app/model.gguf/.codex/history.jsonl")
        let aggregate = fixture.root.appendingPathComponent("app/team/repo/.cache/huggingface/hub/models--demo")
        try fixture.write("app/team/repo/.cache/huggingface/hub/models--demo/file.safetensors")
        try fixture.write("hf-hub", "app/hub")
        let direct = try fixture.write("app/hub/models--direct/file.gguf").deletingLastPathComponent()
        for name in [".gguf", ".safetensors", "old.gguf.part", "raw.bin", "node_modules/tool/ignored.gguf",
                     ".git/ignored.gguf", "mounted/ignored.safetensors"] {
            try fixture.write("app/team/\(name)")
        }
        try fixture.write("other/ignored.gguf")
        try fixture.link("app/team/alias.gguf", to: model)
        let mounted = fixture.root.appendingPathComponent("app/team/mounted")
        let bound = try fixture.write("app/team/bound.safetensors")
        try fixture.mount(mounted)
        try fixture.inspect(workingDirectory: work, mounts: [["bind", bound.path, ""]])
        try fixture.age()
        let quick = await fixture.service.scan(target)
        #expect(Set(quick.items.map(\.path)) == [direct.path, history.path])
        let deep = await fixture.service.scan(target, deep: true)
        #expect(deep.warnings.isEmpty && deep.items.count == 6)
        #expect(Set(deep.items.map(\.path)) == [direct.path, history.path, aggregate.path, local.path, model.path, linked.path])
        let files = deep.items.filter { $0.tool == "Standalone models" }
        #expect(files.count == 3 && Set(files.compactMap(\.project)) == ["repo", "my team"])
        #expect(files.allSatisfy {
            $0.kind == .models && $0.protection != nil && $0.fingerprint.isEmpty &&
                $0.discovery?.contains("metadata only") == true
        })
        #expect(files.totalBytes > 0 && files.totalBytes == files.filter { $0.path != linked.path }.totalBytes)
        for excluded in [mounted, bound] {
            #expect(deep.coverage.contains { $0.path == excluded.path && $0.state == .excluded })
        }
        try fixture.script("docker", #"touch "${0%/*}/called"; exit 1"#)
        let item = try #require(files.first)
        let unmarked = AIItem(target: target, tool: item.tool, kind: item.kind, path: item.path,
                              bytes: item.bytes, modified: item.modified, fingerprint: String(repeating: "a", count: 64),
                              protection: nil)
        for candidate in [item, unmarked] {
            await #expect(throws: (any Error).self) { try await fixture.service.remove(candidate) }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.path + "/called"))
    }

    @Test("Model limits and metadata failures leave other project results intact")
    func standaloneModelLimits() async throws {
        let fixture = try Fixture()
        try fixture.write("model-limit")
        let first = try fixture.write("app/a.gguf")
        try fixture.write("app/b.gguf")
        let project = try fixture.write("app/z-project/.codex/log/run")
        let other = try fixture.write("src/other.safetensors")
        let changed = try fixture.write("code/changed.gguf")
        let failed = try fixture.write("projects/failed.gguf")
        try fixture.script("bin/stat", #"""
            case "$3" in
                */changed.gguf) echo '1 2 a1ff 1 8 42 1600000000 1600000000'; exit 0 ;;
                */failed.gguf) exit 1 ;;
            esac
            shift 2
            exec /usr/bin/stat -f '%d %i %Xp %l %b %z %m %c' "$@"
            """#)
        let report = await fixture.service.scan(target, deep: true)
        #expect(Set(report.items.map(\.path)) == [first.path, project.path, other.path])
        #expect(report.coverage.contains { $0.path.hasSuffix("/app") && $0.state == .limited })
        #expect(report.coverage.contains { $0.path == changed.path && $0.state == .limited })
        #expect(report.coverage.contains { $0.path == failed.path && $0.state == .denied })
        #expect(!AIHistory.complete(report))
    }

    @Test("Deep scans keep weights beside transcripts distinct and read-only without repeating nested walks")
    func modelsAlongsideSessions() async throws {
        let fixture = try Fixture()
        let base = "root/.codex/sessions/run"
        let chat = try fixture.write(base + "/session.jsonl")
        let weights = try fixture.write(base + "/checkpoints/weights.Safetensors")
        let another = try fixture.write("root/.claude/projects/example/result.gguf")
        let linked = try fixture.write("root/.codex/archived_sessions/sub/history.jsonl")
        try fixture.link(base + "/alias.gguf", to: weights)
        try fixture.write(base + "/checkpoints/notes.md")
        try fixture.write(base + "/checkpoints/.gguf")
        try fixture.write(base + "/git/.git/ignored.gguf")
        try fixture.age()
        let quick = await fixture.service.scan(target)
        let deep = await fixture.service.scan(target, deep: true)
        #expect(quick.warnings.isEmpty && deep.warnings.isEmpty)
        #expect(Set(quick.items.map(\.path)) == [chat.path, linked.path])
        #expect(Set(deep.items.filter { $0.kind == .sessions }) == Set(quick.items))
        let models = deep.items.filter { $0.kind == .models }
        #expect(Set(models.map(\.path)) == [weights.path, another.path])
        #expect(models.allSatisfy {
            $0.tool == AIRule.standaloneModelTool && $0.protection != nil && $0.fingerprint.isEmpty
        })
        for model in models {
            await #expect(throws: (any Error).self) { try await fixture.service.remove(model) }
        }
        #expect(FileManager.default.fileExists(atPath: weights.path))
    }

    @Test("Model weights protect temporary folders and their siblings retain normal eligibility")
    func nestedWeights() async throws {
        let fixture = try Fixture()
        let logs = try fixture.write("root/.codex/tmp/job/output.txt")
        let ordinary = try fixture.write("root/.codex/tmp/other/summary.gguf.txt").deletingLastPathComponent()
        let known = try fixture.write("root/.lmstudio/models/version/weights.gguf").deletingLastPathComponent()
        try fixture.age()
        let baseline = await fixture.service.scan(target)
        let job = try #require(baseline.items.first { $0.path == logs.deletingLastPathComponent().path })
        #expect(job.blockedReason == nil)
        let added = try fixture.write("root/.codex/tmp/job/files/trained.SAFETENSORS")
        let other = try fixture.write("tmp/codex/experiment/checkpoint.GgUf")
        try fixture.age()
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty)
            #expect(report.items.count == 4)
            let available = report.items.filter { $0.blockedReason == nil }
            #expect(Set(available.map(\.path)) == [ordinary.path, known.path])
            let protected = report.items.filter { $0.protection != nil && $0.fingerprint.isEmpty }
            #expect(Set(protected.map(\.path)) == [job.path, other.deletingLastPathComponent().path])
        }
        await #expect(throws: (any Error).self) { try await fixture.service.remove(job) }
        #expect(FileManager.default.fileExists(atPath: added.path))
        #expect(FileManager.default.fileExists(atPath: logs.path))
    }

    @Test("Application roots and a custom working directory discover review-only projects")
    func applicationProjects() async throws {
        let fixture = try Fixture()
        let work = fixture.root.appendingPathComponent("build/my team")
        let direct = try ["app", "src", "code", "build/my team"].map {
            try fixture.write($0 + "/repo/.codex/log/run").path
        }
        let hidden = try fixture.write("build/my team/.other/nested/.claude/history.jsonl")
        try fixture.write("build/my team/mounted/repo/.claude/history.jsonl")
        try fixture.write("build/my team/volume/.codex/log/run")
        try fixture.write("build/my team/worktrees/repo/.codex/log/run")
        try fixture.write("build/my team/node_modules/pkg/.codex/log/run")
        try fixture.write("unrelated/repo/.codex/log/run")
        try fixture.link("build/my team/alias", to: fixture.root.appendingPathComponent("unrelated"))
        try fixture.mount(work.appendingPathComponent("mounted"))
        let volume = work.appendingPathComponent("volume").path
        try fixture.inspect(workingDirectory: work, mounts: [["volume", volume, "data"]])
        try fixture.age()
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty)
            #expect(Set(report.items.map(\.path)) == Set(direct + (deep ? [hidden.path] : [])))
            #expect(report.items.allSatisfy { $0.project != nil && $0.protection != nil && $0.fingerprint.isEmpty })
            #expect(report.coverage.contains { $0.path == work.path && $0.state == .checked })
            let exclusions = report.coverage.filter { $0.path == volume && $0.state == .excluded }
            #expect(exclusions.count == 1 && exclusions.first?.detail.contains("data") == true)
        }
    }

    @Test("A working directory nested inside a workspace is traversed exactly once")
    func nestedWorkingDirectory() async throws {
        let fixture = try Fixture()
        let work = fixture.root.appendingPathComponent("workspaces/team")
        let parent = try fixture.write("workspaces/team/.codex/history.jsonl")
        let child = try fixture.write("workspaces/team/repo/.aider.chat.history.md")
        let directory = try JSONEncoder().encode(work.path + "/")
        try fixture.write("inspection", String(decoding: directory, as: UTF8.self))
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(Set(report.items.map(\.path)) == [parent.path, child.path])
            for directory in [work, work.appendingPathComponent("repo")] {
                #expect(report.coverage.filter { $0.path == directory.path && $0.state == .checked }.count == 1)
            }
        }
    }

    @Test("A working directory inside a measured store cannot double-count its contents")
    func workingDirectoryInStore() async throws {
        let fixture = try Fixture()
        let job = fixture.root.appendingPathComponent("app/repo/.codex/tmp/job")
        try fixture.write("app/repo/.codex/tmp/job/.aider.chat.history.md")
        try fixture.write("app/repo/.codex/tmp/job/shard.safetensors")
        try fixture.write("app/repo/.codex/tmp/job/child/.claude/history.jsonl")
        try fixture.inspect(workingDirectory: job)
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.items.map(\.path) == [job.path])
        #expect(report.items.first?.protection != nil)
        #expect(report.coverage.contains { $0.path == job.path && $0.state == .excluded })
    }

    @Test("A working directory equal to a fixed root shares one quick budget without starving other roots")
    func quickProjectLimit() async throws {
        let fixture = try Fixture()
        let app = fixture.root.appendingPathComponent("app")
        for index in 0..<255 { try fixture.write("app/pkg-\(index)/readme") }
        let found = try fixture.write("app/y-project/.codex/log/run")
        try fixture.write("app/z-omitted/.codex/log/run")
        let sibling = try fixture.write("src/repo/.claude/history.jsonl")
        try fixture.inspect(workingDirectory: app)
        let report = await fixture.service.scan(target)
        #expect(Set(report.items.map(\.path)) == [found.path, sibling.path])
        #expect(report.coverage.filter { $0.path == app.path && $0.state == .limited }.count == 1)
        #expect(!AIHistory.complete(report))
    }

    @Test("Docker reports a bounded deep search without losing the last reachable project")
    func deepProjectLimit() async throws {
        let fixture = try Fixture()
        let found = try fixture.write("workspace/a/b/c/d/e/f/.codex/log/log")
        try fixture.write("workspace/a/b/c/d/e/f/g/.codex/log/too-deep")
        let model = try fixture.write("workspace/a/b/c/d/e/f/z.gguf")
        let report = await fixture.service.scan(target, deep: true)
        #expect(Set(report.items.map(\.path)) == [found.path, model.path])
        #expect(report.coverage.contains { $0.path.hasSuffix("/workspace") && $0.state == .limited })
        #expect(!AIHistory.complete(report))
    }

    @Test("Named and renamed homes share one project limit and leave the model budget intact")
    func overlappingProjectLimits() async throws {
        let fixture = try Fixture()
        try fixture.write("project-limit")
        let first = "workspaces/a-copy"
        let expected = [
            try fixture.write("\(first)/.codex/log/run"),
            try fixture.write("\(first)/logs_2.sqlite"),
            try fixture.write("\(first)/sessions/year/chat.jsonl"),
            try fixture.write("\(first)/tmp/job/embedded.gguf").deletingLastPathComponent(),
            try fixture.write("workspaces/b-project/.claude/history.jsonl"),
            try fixture.write("workspaces/z-weights.safetensors"),
            try fixture.write("src/independent/.codex/history.jsonl"),
        ]
        try fixture.write("workspaces/c-omitted/.codex/history.jsonl")
        try fixture.write("workspaces/c-omitted/state_5.sqlite")
        try fixture.write("workspaces/c-omitted/sessions/ignored.jsonl")
        let report = await fixture.service.scan(target, deep: true)
        #expect(Set(report.items.map(\.path)) == Set(expected.map(\.path)))
        #expect(report.items.count == expected.count)
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        let limits = report.coverage.filter { $0.state == .limited }
        #expect(limits.count == 1 && limits.first?.path.hasSuffix("/workspaces") == true)
        #expect(!AIHistory.complete(report))
    }

    @Test("Project instructions and Cursor workspaces protect enclosing temporary data")
    func projectProtection() async throws {
        let fixture = try Fixture()
        try fixture.write("tmp/codex/one/AGENTS.md")
        try fixture.write("tmp/claude/two/.cursor/rules/guide.mdc")
        try fixture.write("tmp/apptec-agent/three/.cursor/projects/team/session")
        try fixture.write("tmp/codex/four/.cursor/worktrees/project")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.count == 4)
        #expect(report.items.allSatisfy { $0.blockedReason != nil && $0.fingerprint.isEmpty })
    }

    @Test("Nested AI instructions qualify project caches and protect enclosing scratch data")
    func nestedProjectInstructions() async throws {
        let fixture = try Fixture()
        let markers = AIRule.projectInstructionFiles + AIRule.projectInstructionDirectories.map { $0 + "/guide.md" }
            + [".clinerules", "AGENTS.override.md", "CLAUDE.local.md"]
        var expected = Set<String>()
        for (index, marker) in markers.enumerated() {
            let project = "workspaces/project-\(index)"
            let scratch = "tmp/codex/job-\(index)"
            try fixture.write("\(project)/\(marker)")
            try fixture.write("\(project)/Package.swift")
            try fixture.write("\(project)/.build/build.db")
            try fixture.write("\(scratch)/\(marker)")
            expected.insert(fixture.root.appendingPathComponent("\(project)/.build").path)
            expected.insert(fixture.root.appendingPathComponent(scratch).path)
        }
        for folder in ["workspaces/plain", "workspaces/linked", "workspaces/mounted", "workspaces/file",
                       "workspaces/directory", "custom user"] {
            try fixture.write("\(folder)/Package.swift")
            try fixture.write("\(folder)/.build/build.db")
        }
        try fixture.write("workspaces/plain/.github/README.md")
        try fixture.write("workspaces/file/.github/instructions")
        try fixture.write("workspaces/directory/.claude/CLAUDE.md/data")
        try fixture.write("workspaces/linked/.claude/other")
        try fixture.link("workspaces/linked/.github", to: fixture.root.appendingPathComponent("workspaces/project-0/.github"))
        let mounted = try fixture.write("workspaces/mounted/.github/copilot-instructions.md")
        try fixture.mount(mounted)
        try fixture.write("custom user/.claude/rules/personal.md")
        try fixture.write("custom user/.claude/CLAUDE.md")
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent("custom user"))
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(Set(report.items.map(\.path)) == expected)
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
    }

    @Test("Python caches share one manifest check and never double count nested artifacts")
    func projectBuildCaches() async throws {
        let fixture = try Fixture()
        let markers = ["AGENTS.override.md", "CLAUDE.local.md", ".github/prompts/task.prompt.md", ".github/agents/agent.md"]
        let caches = [".pytest_cache": "pytest", ".mypy_cache": "mypy", ".ruff_cache": "Ruff"]
        var expected: [String: String] = [:]
        for (index, marker) in markers.enumerated() {
            let base = "workspaces/python-\(index)"
            try fixture.write("\(base)/\(marker)")
            try fixture.write("\(base)/pyproject.toml")
            for (folder, tool) in caches {
                let cache = try fixture.write("\(base)/\(folder)/weights.gguf").deletingLastPathComponent()
                try fixture.write("\(base)/\(folder)/nested/.codex/history.jsonl")
                expected[cache.path] = tool
            }
            try fixture.write("\(base)/.build/no-package")
        }
        let unrelated = try fixture.write("workspaces/python-0/.ruff_cache-copy/notes")
        for name in ["plain", "no-manifest", "mounted", "wrong-type"] {
            let base = "workspaces/\(name)"
            for folder in caches.keys { try fixture.write("\(base)/\(folder)/untagged.gguf") }
            if name != "plain" && name != "wrong-type" { try fixture.write("\(base)/AGENTS.override.md") }
            if name != "no-manifest" { try fixture.write("\(base)/pyproject.toml") }
        }
        try fixture.write("workspaces/wrong-type/.github/agents")
        try fixture.link("workspaces/wrong-type/.github/prompts", to: fixture.root.appendingPathComponent("workspaces/python-2/.github/prompts"))
        let work = fixture.root.appendingPathComponent("workspaces/python-0/.ruff_cache/nested")
        let base = fixture.root.path + "/workspaces/"
        try fixture.inspect(workingDirectory: work, mounts: [
            ["bind", base + "mounted/pyproject.toml", ""], ["tmpfs", base + "python-0/temp", ""],
            ["tmpfs", base + "no-manifest/temp", ""],
        ])
        try fixture.age()
        let probes = try fixture.write("probes", "")
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty && report.items.count == expected.count)
            #expect(Set(report.items.map(\.path)) == Set(expected.keys))
            #expect(report.items.allSatisfy {
                $0.kind == .caches && $0.tool == expected[$0.path] && $0.protection != nil && $0.fingerprint.isEmpty
            })
            #expect(report.coverage.contains { $0.path == work.path && $0.state == .excluded })
            if !deep {
                let paths = try String(contentsOf: probes, encoding: .utf8).split(separator: "\n")
                #expect(paths.filter { $0 == base + "python-0/pyproject.toml" }.count == 1)
                #expect(paths.filter { $0 == base + "python-0/AGENTS.override.md" }.count == 1)
                #expect(!paths.contains { $0 == base + "no-manifest/AGENTS.override.md" })
            }
        }
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test("A project that is also the container home is counted once and stays read-only", arguments: [false, true])
    func projectHome(_ overrideMatchesHome: Bool) async throws {
        let fixture = try Fixture()
        if overrideMatchesHome { try fixture.write("unsafe") }
        try fixture.write("custom user/CLAUDE.md")
        let chat = try fixture.write("custom user/.codex/history.jsonl")
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent("custom user"))
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.map(\.path) == [chat.path])
        let item = try #require(report.items.first)
        #expect(item.project == "custom user")
        #expect(item.protection != nil && item.fingerprint.isEmpty)
    }

    @Test("Shared tool homes keep separate projects visible without reentering measured stores",
          arguments: ["workspace", "claude state", "caches"])
    func projectToolHome(_ home: String) async throws {
        let fixture = try Fixture()
        if home == "workspace" { try fixture.write("generic") }
        let folder = home == "workspace" ? "tmp" : home == "claude state" ? "debug" : "whisper"
        let aggregate = fixture.root.appendingPathComponent("\(home)/\(folder)/saved")
        try fixture.write("\(home)/\(folder)/saved/.codex/log/embedded")
        let chat = try fixture.write("\(home)/repo/.claude/history.jsonl")
        let nested = try fixture.write("\(home)/repo/nested/.codex/log/deep")
        try fixture.write("\(home)/mounted/.codex/log/excluded")
        let work = fixture.root.appendingPathComponent(home)
        let mounted = work.appendingPathComponent("mounted")
        try fixture.mount(mounted)
        try fixture.inspect(workingDirectory: work)
        try fixture.age()
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            let expected = [aggregate.path, chat.path] + (deep ? [nested.path] : [])
            #expect(report.warnings.isEmpty && report.items.count == expected.count)
            #expect(Set(report.items.map(\.path)) == Set(expected))
            #expect(report.coverage.contains { $0.path == mounted.path && $0.state == .excluded })
            for item in report.items where item.path != aggregate.path {
                #expect(item.protection != nil && item.fingerprint.isEmpty && item.project != nil)
            }
            let store = try #require(report.items.first { $0.path == aggregate.path })
            #expect((store.blockedReason != nil) == (home == "workspace"))
        }
        try fixture.inspect(workingDirectory: aggregate)
        let inside = await fixture.service.scan(target, deep: true)
        #expect(inside.coverage.contains { $0.path == aggregate.path && $0.state == .excluded })
        #expect(!inside.items.contains { $0.path.hasPrefix(aggregate.path + "/") })
    }

    @Test("A workspace shared with a model home still discovers projects outside the hub")
    func projectModelHome() async throws {
        let fixture = try Fixture()
        try fixture.write("hf-home", "app")
        try fixture.write("app/hub/models--demo/.codex/log/embedded")
        let model = fixture.root.appendingPathComponent("app/hub/models--demo")
        let data = try fixture.write("app/datasets/weights.gguf").deletingLastPathComponent()
        let xet = try fixture.write("app/xet/nested/checkpoint.safetensors").deletingLastPathComponent().deletingLastPathComponent()
        try fixture.write("app/datasets/.codex/history.jsonl")
        try fixture.write("app/xet/.claude/history.jsonl")
        let chat = try fixture.write("app/repo/.codex/history.jsonl")
        try fixture.inspect(workingDirectory: model)
        try fixture.age()
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty)
            #expect(Set(report.items.map(\.path)) == [model.path, chat.path, data.path, xet.path])
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
            #expect(report.coverage.contains { $0.path == model.path && $0.state == .excluded })
        }
    }

    @Test("Claude tool results form one protected group per session across homes and projects")
    func savedToolResults() async throws {
        let fixture = try Fixture()
        let id = UUID().uuidString
        let chat = try fixture.write("root/.claude/projects/team/\(id).jsonl")
        let stores = [
            "root/.claude/projects/team": "team",
            "claude state/projects/custom": "custom",
            "app/repo/.claude/projects/other": "repo",
        ]
        var expected: [String: String] = [:]
        for (base, project) in stores {
            let folder = "\(base)/\(id)/tool-results"
            try fixture.write("\(folder)/structured.jsonl")
            try fixture.write("\(folder)/plain.txt")
            expected[fixture.root.appendingPathComponent(folder).path] = project
        }
        try fixture.write("root/.claude/projects/team/not-a-session/tool-results/output.jsonl")
        try fixture.write("root/.claude/projects/team/\(id)/extra/tool-results/output.jsonl")
        try fixture.write("tmp/claude/run/.claude/projects/team/\(id)/tool-results/data")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(report.items.count == expected.count + 2)
        #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [chat.path])
        let scratch = try #require(report.items.first { $0.path.hasSuffix("/tmp/claude/run") })
        #expect(scratch.protection != nil && scratch.fingerprint.isEmpty)
        for (path, project) in expected {
            let item = try #require(report.items.first { $0.path == path })
            #expect(item.tool == "Claude Code" && item.kind == .sessions && item.project == project)
            #expect(item.bytes > 0 && item.protection != nil && item.fingerprint.isEmpty)
            #expect(item.discovery?.contains("saved tool results") == true)
        }
    }

    @Test("Old individual Claude output selections cannot remove saved results from a custom home")
    func staleToolResult() async throws {
        let fixture = try Fixture()
        let base = "claude state/projects/team/\(UUID().uuidString)"
        let chat = try fixture.write("\(base).jsonl")
        let output = try fixture.write("\(base)/tool-results/result.jsonl")
        let index = try #require(AIRule.homeRules.firstIndex { $0.relativePath == ".claude/projects" })
        // Replay the old transcript format, with matching stat data at both checks.
        let row = "1 2 81a4 1 8 5 1600000000 1600000000"
        let batches = try fixture.write("batches", "\(index)\02\0\(chat.path)\0\(output.path)\0\(row)\n\(row)\n\0end\0")
        let before = await fixture.service.scan(target)
        let normal = try #require(before.items.first { $0.path == chat.path })
        let stale = try #require(before.items.first { $0.path == output.path })
        #expect(normal.blockedReason == nil && stale.blockedReason == nil)
        try FileManager.default.removeItem(at: batches)
        try fixture.script("bin/stat", "shift 2; for path do echo '\(row)'; done")
        await #expect(throws: (any Error).self) { try await fixture.service.remove(stale) }
        try await fixture.service.remove(normal)
        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(!FileManager.default.fileExists(atPath: chat.path))
    }

    @Test("A failed session stat keeps readable siblings paired with their metadata")
    func partialSessionBatch() async throws {
        let fixture = try Fixture()
        let first = try fixture.write("root/.codex/sessions/first.jsonl")
        let missing = try fixture.write("root/.codex/sessions/missing.jsonl")
        let second = try fixture.write("root/.codex/sessions/second.jsonl", "second session")
        try fixture.script("bin/stat", #"""
        shift 2
        status=0
        for path do
            case "$path" in
                */missing.jsonl) status=1 ;;
                *) /usr/bin/stat -f '%d %i %Xp %l %b %z %m %c' "$path" || exit 1 ;;
            esac
        done
        exit "$status"
        """#)
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(!report.warnings.isEmpty)
        #expect(Set(report.items.map(\.path)) == [first.path, second.path])
        let item = try #require(report.items.first { $0.path == second.path })
        try await fixture.service.remove(item)
        #expect(!FileManager.default.fileExists(atPath: second.path))
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: missing.path))
    }

    @Test("Hard links count once within an item and keep it protected")
    func sharedModel() async throws {
        let fixture = try Fixture()
        let blob = try fixture.write("root/.ollama/models/blob")
        let other = try fixture.write("root/.ollama/models/other")
        let models = blob.deletingLastPathComponent()
        try FileManager.default.linkItem(at: blob, to: models.appendingPathComponent("alias"))
        try fixture.age()
        var expected: Int64 = 0
        for entry in [models, blob, other] {
            var info = stat()
            try #require(lstat(entry.path, &info) == 0)
            expected += info.st_blocks * 512
        }
        let report = await fixture.service.scan(target)
        let item = try #require(report.items.first { $0.path == models.path })
        #expect(item.bytes == expected)
        #expect(item.protection != nil)
        let unmarked = AIItem(target: target, tool: item.tool, kind: item.kind, path: item.path,
                              bytes: item.bytes, modified: item.modified, fingerprint: item.fingerprint,
                              protection: nil)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(unmarked) }
        #expect(FileManager.default.fileExists(atPath: blob.path))
    }

    @Test("Only reviewed JSONL files and dedicated item paths are eligible")
    func selectedOnly() async throws {
        let fixture = try Fixture()
        let session = try fixture.write("root/.codex/sessions/2025/- a '$(echo injected)'\n.jsonl")
        let sibling = try fixture.write("root/.codex/sessions/2025/other.jsonl")
        let secret = try fixture.write("root/.codex/auth.json")
        try fixture.write("home/test/.claude/projects/group/backup.jsonl")
        try fixture.write("home/test/.claude/projects/group/MEMORY.md")
        try fixture.write("custom user/.ollama/models/deep/blob")
        let scratch = try fixture.write("tmp/apptec-agent/old session/data")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(report.items.count == 5)
        #expect(report.items.allSatisfy { $0.bytes > 0 && $0.blockedReason == nil })
        let selected = try #require(report.items.first { $0.path == session.path })
        try await fixture.service.remove(selected)
        let folder = try #require(report.items.first { $0.kind == .scratch })
        try await fixture.service.remove(folder)
        #expect(!FileManager.default.fileExists(atPath: session.path))
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
        #expect(FileManager.default.fileExists(atPath: secret.path))
        await #expect(throws: (any Error).self) { try await fixture.service.remove(selected) }
    }

    @Test("Recent children, Git worktrees, external links and nested mounts are protected")
    func protections() async throws {
        let fixture = try Fixture()
        let outside = try fixture.write("outside/keep")
        try fixture.write("tmp/apptec-agent/session/worktrees/project/.git")
        try fixture.write("root/.claude/projects/repo/.git")
        try fixture.write("root/.claude/projects/repo/nested/content.jsonl")
        let recent = try fixture.write("tmp/apptec-agent/recent/change")
        let mounted = try fixture.write("custom user/.codex/cache/sub/bound/data")
        try fixture.mount(mounted.deletingLastPathComponent())
        try fixture.link("tmp/apptec-agent/link", to: outside)
        try fixture.link("root/.codex", to: fixture.root.appendingPathComponent("custom user/.codex"))
        try fixture.age()
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: recent.path)
        let report = await fixture.service.scan(target)
        #expect(report.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/projects/repo") })
        #expect(AIHistory.complete(report))
        #expect(report.items.count == 2)
        for item in report.items {
            #expect(item.blockedReason != nil)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
        #expect(FileManager.default.fileExists(atPath: outside.path))
        #expect(FileManager.default.fileExists(atPath: mounted.path))
    }

    @Test("Replacement, mount changes and ancestor link swaps prevent removal")
    func revalidation() async throws {
        let fixture = try Fixture()
        let itemPath = "tmp/apptec-agent/old/file"
        let original = try fixture.write(itemPath)
        try fixture.age()
        let report = await fixture.service.scan(target)
        let item = try #require(report.items.first)
        #expect(item.blockedReason == nil)
        try fixture.mount(original)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        try fixture.mount(nil)
        try FileManager.default.moveItem(at: original, to: fixture.root.appendingPathComponent("saved"))
        try fixture.write(itemPath)
        try fixture.age()
        await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        let refreshed = await fixture.service.scan(target)
        let replacement = try #require(refreshed.items.first)
        let parent = original.deletingLastPathComponent().deletingLastPathComponent()
        let moved = fixture.root.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: parent, to: moved)
        try fixture.link("tmp/apptec-agent", to: moved)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(replacement) }
        #expect(FileManager.default.fileExists(atPath: original.path))
    }

    @Test("Configured homes and single-file histories use the same allowlist")
    func configuredHomes() async throws {
        let fixture = try Fixture()
        let history = try fixture.write("codex state/history.jsonl")
        let session = try fixture.write("claude state/projects/team/session.jsonl")
        let model = try fixture.write("caches/whisper/model")
        let aider = try fixture.write("root/.aider.chat.history.md")
        let secrets = try fixture.write("codex state/auth.json")
        let backup = try fixture.write("codex state/db-backups/backup")
        let recovery = try fixture.write("claude state/file-history/recovery")
        let database = try fixture.write("home/alex/.local/share/opencode/opencode.db")
        let journal = try fixture.write("home/alex/.local/share/opencode/opencode.db-journal")
        let wal = try fixture.write("codex state/logs_2.sqlite-wal")
        try fixture.write("codex state/unrelated.sqlite-wal")
        let workspace = try fixture.write("tmp/claude-501/project/log")
        try fixture.write("tmp/claude-501-not-a-uid/work")
        try fixture.write("claude state/projects/team/README.md")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        let selectable = report.items.filter { $0.blockedReason == nil }
        let protected = report.items.filter { $0.blockedReason != nil }
        #expect(Set(selectable.map(\.path)) == [history.path, session.path, model.path, aider.path])
        #expect(Set(protected.map(\.path)) == [
            backup.path, recovery.path, database.path, journal.path, wal.path,
            workspace.deletingLastPathComponent().deletingLastPathComponent().path,
        ])
        for item in protected {
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
        // Removal must independently omit review-only rules even with stale UI state.
        let record = try #require(protected.first { $0.path == database.path })
        let unmarked = AIItem(target: target, tool: record.tool, kind: record.kind, path: record.path,
                              bytes: record.bytes, modified: record.modified, fingerprint: record.fingerprint,
                              protection: nil)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(unmarked) }
        for item in selectable {
            try await fixture.service.remove(item)
            #expect(!FileManager.default.fileExists(atPath: item.path))
        }
        for saved in [secrets, backup, recovery, database, workspace] {
            #expect(FileManager.default.fileExists(atPath: saved.path))
        }
    }

    @Test("Shared Hugging Face blobs and locks remain protected alongside dedicated model repositories")
    func protectedHubChildren() async throws {
        let fixture = try Fixture()
        var repositories = Set<String>()
        var protected = Set<String>()
        for hub in ["root/.cache/huggingface/hub", "caches/huggingface/hub"] {
            let model = try fixture.write("\(hub)/models--sample/blobs/weight")
            repositories.insert(model.deletingLastPathComponent().deletingLastPathComponent().path)
            for name in ["blobs", ".locks"] {
                let file = try fixture.write("\(hub)/\(name)/entry")
                protected.insert(file.deletingLastPathComponent().path)
            }
        }
        try fixture.write("tmp/codex/saved/.cache/huggingface/hub/.locks/lock")
        protected.insert(fixture.root.appendingPathComponent("tmp/codex/saved").path)
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(Set(report.items.filter { $0.blockedReason == nil }.map(\.path)) == repositories)
        #expect(Set(report.items.filter { $0.protection != nil && $0.fingerprint.isEmpty }.map(\.path)) == protected)
    }

    @Test("Copilot, OpenClaw and vLLM can share a workspace while reporting only dedicated stores")
    func sharedConfiguredHomes() async throws {
        let fixture = try Fixture()
        let base = "service data"
        for setting in ["copilot-home", "vllm-cache", "openclaw-state"] { try fixture.write(setting, base + "/") }
        let session = try fixture.write("\(base)/session-state/run/events.jsonl").deletingLastPathComponent()
        let archive = try fixture.write("\(base)/history-session-state/old/backup").deletingLastPathComponent()
        let commands = try fixture.write("\(base)/command-history-state/data").deletingLastPathComponent()
        let logs = try fixture.write("\(base)/logs/run.log")
        let database = try fixture.write("\(base)/session-store.db-shm")
        let cache = try fixture.write("\(base)/torch_compile_cache/model.gguf").deletingLastPathComponent()
        let chat = try fixture.write("\(base)/agents/local/sessions/chat").deletingLastPathComponent()
        let journal = try fixture.write("\(base)/agents/local/agent/openclaw-agent.sqlite-journal")
        let project = try fixture.write("\(base)/repo/.codex/history.jsonl")
        let loose = try fixture.write("\(base)/repo/weights.gguf")
        try fixture.write("\(base)/session-state/run/embedded.gguf")
        try fixture.write("\(base)/command-history-state/.codex/log/embedded")
        try fixture.write("\(base)/torch_compile_cache/.claude/history.jsonl")
        try fixture.write("\(base)/agents/local/config/ignored.gguf")
        for unrelated in ["auth.json", "session-store.db-save", "chat.jsonl", "other.db", "agents/local/agent/settings.json"] {
            try fixture.write("\(base)/\(unrelated)")
        }
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent(base))
        try fixture.age()
        let copilot = Set([session.path, archive.path, commands.path, logs.path, database.path])
        for deep in [false, true] {
            let expected = copilot.union([chat.path, journal.path, cache.path, project.path] + (deep ? [loose.path] : []))
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty && report.items.count == expected.count)
            #expect(Set(report.items.map(\.path)) == expected)
            let coverage = report.coverage.filter { $0.path == fixture.root.path + "/" + base && $0.state == .checked }
            #expect(coverage.count == 1 && coverage.first?.detail.contains("workspace") == true)
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
            #expect(Set(report.items.filter { $0.tool == "GitHub Copilot" }.map(\.path)) == copilot)
            #expect(report.items.first { $0.path == cache.path }?.tool == "vLLM")
            #expect(Set(report.items.filter { $0.tool == "OpenClaw" }.map(\.path)) == [chat.path, journal.path])
        }
    }

    @Test("New tool homes protect previous transcripts, enclosing scratch, and colliding logs")
    func nestedConfiguredHomes() async throws {
        let fixture = try Fixture()
        let state = "root/.codex/sessions/saved"
        let old = try fixture.write("\(state)/private.jsonl")
        let session = try fixture.write("\(state)/session-state/local/events.jsonl").deletingLastPathComponent()
        let job = "tmp/codex/training"
        let cache = try fixture.write("\(job)/torch_compile_cache/cache").deletingLastPathComponent()
        let chat = try fixture.write("\(job)/state/agents/main/sessions/chat").deletingLastPathComponent()
        let log = try fixture.write("root/.config/Cursor/logs/run")
        try fixture.age()
        let before = await fixture.service.scan(target)
        let previous = try #require(before.items.first { $0.path == old.path })
        let staleJob = try #require(before.items.first { $0.path.hasSuffix("/" + job) })
        let staleLog = try #require(before.items.first { $0.path == log.path })
        #expect([previous, staleJob, staleLog].allSatisfy { $0.blockedReason == nil })
        try fixture.write("copilot-home", state)
        try fixture.write("vllm-cache", job)
        try fixture.write("openclaw-state", job + "/state")
        let report = await fixture.service.scan(target, deep: true)
        #expect(Set(report.items.map(\.path)) == [session.path, cache.path, chat.path, log.path])
        #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [log.path])
        for item in [previous, staleJob] {
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: item.path))
        }
        try fixture.write("copilot-home", "root/.config/Cursor")
        let overlap = await fixture.service.scan(target)
        let logs = overlap.items.filter { $0.path == log.path }
        #expect(logs.count == 1 && logs.first?.protection != nil && logs.first?.fingerprint.isEmpty == true)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(staleLog) }
        #expect(FileManager.default.fileExists(atPath: log.path))
    }

    @Test("Invalid, linked or mounted custom homes never become inventory roots")
    func excludedConfiguredHomes() async throws {
        let fixture = try Fixture()
        for path in ["data", "custom user"] {
            try fixture.write("\(path)/logs/output")
            try fixture.write("\(path)/torch_compile_cache/data")
            try fixture.write("\(path)/agents/id/sessions/private")
        }
        let data = fixture.root.appendingPathComponent("data")
        try fixture.link("alias", to: data)
        let watched = try fixture.write("find-roots", "")
        for path in ["custom user", "data/../data", "alias", "data"] {
            if path == "data" { try fixture.inspect(mounts: [["volume", data.path, "external"]]) }
            for setting in ["copilot-home", "vllm-cache", "openclaw-state"] { try fixture.write(setting, path) }
            let report = await fixture.service.scan(target, deep: true)
            #expect(report.warnings.isEmpty && report.items.isEmpty)
        }
        let probes = try String(contentsOf: watched, encoding: .utf8)
        #expect(probes.isEmpty)
    }

    @Test("Default homes and an indirect vLLM cache keep one measurement per location")
    func defaultConfiguredHomes() async throws {
        let fixture = try Fixture()
        try fixture.write("copilot-home", "root/.copilot/")
        try fixture.write("openclaw-state", "root/.openclaw")
        try fixture.write("vllm-cache", "caches/vllm/")
        let copilot = try fixture.write("root/.copilot/logs/run")
        let chat = try fixture.write("root/.openclaw/agents/local/sessions/data").deletingLastPathComponent()
        let cache = try fixture.write("caches/vllm/torch_compile_cache/data").deletingLastPathComponent()
        let expected = [copilot.path, chat.path, cache.path].sorted()
        let watched = try fixture.write("find-roots", "")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty && report.items.map(\.path).sorted() == expected)
        #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [copilot.path])
        let roots = try String(contentsOf: watched, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(roots.sorted() == expected)
    }

    @Test("Relocated models and OpenCode data report only dedicated stores, always read-only")
    func relocatedStores() async throws {
        let fixture = try Fixture()
        try fixture.write("hf-home", "app/models/hf/")
        try fixture.write("torch-home", "app/models/pt")
        try fixture.write("data-home", "app/user data")
        let hub = try fixture.write("app/models/hf/hub/models--demo/weights").deletingLastPathComponent()
        let checkpoint = try fixture.write("app/models/pt/hub/checkpoints/model.pt")
        let database = try fixture.write("app/user data/opencode/opencode.db")
        let journal = try fixture.write("app/user data/opencode/opencode.db-wal")
        let log = try fixture.write("app/user data/opencode/log/run")
        try fixture.write("app/models/hf/token")
        try fixture.write("app/models/hf/.codex/log/unrelated")
        try fixture.write("app/models/pt/hub/other")
        try fixture.write("app/user data/opencode/auth.json")
        try fixture.age()
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty)
            #expect(Set(report.items.map(\.path)) == [hub.path, checkpoint.path, database.path, journal.path, log.path])
            #expect(Set(report.items.map(\.tool)) == ["Hugging Face", "PyTorch", "OpenCode"])
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        }
    }

    @Test("Explicit defaults retain normal rules while shared model hubs count checkpoints once")
    func modelHomeOverlap() async throws {
        let fixture = try Fixture()
        try fixture.write("hf-home", "root/.cache/huggingface")
        try fixture.write("torch-home", "caches/torch")
        try fixture.write("data-home", "custom user/.local/share")
        try fixture.write("root/.cache/huggingface/hub/models--default")
        try fixture.write("caches/torch/hub/checkpoints/model.pt")
        try fixture.write("custom user/.local/share/opencode/log/run")
        try fixture.age()
        let standard = await fixture.service.scan(target)
        #expect(standard.items.count == 3 && standard.items.allSatisfy { $0.blockedReason == nil })
        try fixture.write("hf-home", "shared")
        try fixture.write("torch-home", "shared")
        let model = try fixture.write("shared/hub/models--test")
        let checkpoint = try fixture.write("shared/hub/checkpoints/weights.pt")
        let report = await fixture.service.scan(target)
        let extra = report.items.filter { $0.path.hasPrefix(fixture.root.path + "/shared/") }
        #expect(Set(extra.map(\.path)) == [model.path, checkpoint.path])
        #expect(extra.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
    }

    @Test("Direct model overrides count named folders once and leave sibling projects visible")
    func sharedDirectModels() async throws {
        let fixture = try Fixture()
        try fixture.write("hf-hub", "app/")
        try fixture.write("ollama-models", "app")
        let ollama = ["blobs", "manifests"]
        let hub = ["models--team--model", "datasets--team--data", "spaces--demo", "kernels--demo", ".locks"]
        for folder in ollama + hub {
            try fixture.write("app/\(folder)/.codex/history.jsonl")
        }
        let sibling = try fixture.write("app/repo/.codex/history.jsonl")
        try fixture.write("app/models--/unrelated")
        try fixture.write("app/models--file")
        try fixture.write("app/private/notes")
        try fixture.write("app/token")
        try fixture.inspect(workingDirectory: fixture.root.appendingPathComponent("app/blobs"))
        try fixture.age()
        for deep in [false, true] {
            let report = await fixture.service.scan(target, deep: deep)
            #expect(report.warnings.isEmpty)
            #expect(report.items.count == ollama.count + hub.count + 1)
            #expect(report.items.filter { $0.kind != .models }.map(\.path) == [sibling.path])
            for (tool, folders) in [("Ollama", ollama), ("Hugging Face", hub)] {
                let stores = report.items.filter { $0.tool == tool && $0.kind == .models }
                #expect(Set(stores.map(\.path)) == Set(folders.map { fixture.root.path + "/app/" + $0 }))
                #expect(stores.allSatisfy { $0.bytes > 0 && $0.discovery?.contains(tool) == true })
            }
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        }
    }

    @Test("Nested direct caches can share a data home and never count a measured child twice", arguments: [false, true])
    func nestedDirectModels(_ ollamaOutside: Bool) async throws {
        let fixture = try Fixture()
        let outer = "shared cache"
        let inner = "\(outer)/nested"
        let ollama = ollamaOutside ? outer : inner
        let hub = ollamaOutside ? inner : outer
        try fixture.write("ollama-models", ollama)
        try fixture.write("hf-hub", hub)
        try fixture.write("data-home", outer)
        let blobs = try fixture.write("\(ollama)/blobs/data").deletingLastPathComponent()
        let repo = try fixture.write("\(hub)/models--demo/data").deletingLastPathComponent()
        let database = try fixture.write("\(outer)/opencode/opencode.db")
        let report = await fixture.service.scan(target)
        #expect(Set(report.items.map(\.path)) == [blobs.path, repo.path, database.path])
        #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        try fixture.write(ollamaOutside ? "hf-hub" : "ollama-models", "\(outer)/blobs")
        try fixture.write("\(outer)/blobs/manifests/tag")
        try fixture.write("\(outer)/blobs/models--demo/data")
        let overlap = await fixture.service.scan(target, deep: true)
        var expected = Set([fixture.root.path + "/\(outer)/blobs", database.path])
        if !ollamaOutside { expected.insert(repo.path) }
        #expect(Set(overlap.items.map(\.path)) == expected)
        #expect(overlap.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
    }

    @Test("A standard cache shared by two direct overrides uses only read-only named stores")
    func sharedDefaultModels() async throws {
        let fixture = try Fixture()
        let base = "root/.cache/huggingface/hub"
        try fixture.write("hf-hub", base)
        try fixture.write("ollama-models", base)
        let names = ["manifests", "blobs", "models--team--demo"]
        for name in names + ["unrelated"] { try fixture.write("\(base)/\(name)/file") }
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(Set(report.items.map(\.path)) == Set(names.map { fixture.root.path + "/\(base)/" + $0 }))
        #expect(report.items.allSatisfy { $0.kind == .models && $0.protection != nil && $0.fingerprint.isEmpty })
    }

    @Test("Direct model roots skip mounted subtrees, links and broad or invalid overrides")
    func excludedDirectModels() async throws {
        let fixture = try Fixture()
        try fixture.write("hf-hub", "models")
        try fixture.write("ollama-models", "alias")
        let found = try fixture.write("models/models--local/file").deletingLastPathComponent()
        let mounted = try fixture.write("models/models--mounted/nested/file").deletingLastPathComponent()
        let bound = try fixture.write("models/datasets--mounted/file").deletingLastPathComponent()
        try fixture.write("other/blobs/data")
        try fixture.write("other/models--test/data")
        try fixture.write("custom user/models--test/data")
        try fixture.link("models/models--linked", to: fixture.root.appendingPathComponent("other"))
        try fixture.link("alias", to: fixture.root.appendingPathComponent("other"))
        try fixture.mount(mounted)
        try fixture.inspect(mounts: [["bind", bound.path, ""]])
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(report.items.map(\.path) == [found.path])
        #expect(report.items.first?.protection != nil && report.items.first?.fingerprint.isEmpty == true)
        try fixture.write("hf-hub", "custom user")
        try fixture.write("ollama-models", "models/../other")
        let invalid = await fixture.service.scan(target)
        #expect(invalid.items.isEmpty)
        // The ignored broad override cannot mask a usable direct store.
        try fixture.write("hf-home", "custom user")
        try fixture.write("hf-hub", "custom user/hub")
        let direct = try fixture.write("custom user/hub/models--demo/data").deletingLastPathComponent()
        let valid = await fixture.service.scan(target)
        #expect(valid.items.map(\.path) == [direct.path])
        #expect(valid.items.first?.protection != nil)
    }

    @Test("Matching hub overrides retain unmounted repositories beside mounted stores",
          arguments: ["models", "caches/huggingface"])
    func matchingHubOverrides(_ home: String) async throws {
        let fixture = try Fixture()
        let hub = "\(home)/hub"
        try fixture.write("hf-hub", hub + "/")
        let local = try fixture.write("\(hub)/models--local/weight").deletingLastPathComponent()
        let shared = try fixture.write("\(hub)/blobs/weight").deletingLastPathComponent()
        let mounted = try fixture.write("\(hub)/models--remote/volume/weight").deletingLastPathComponent()
        let bound = try fixture.write("\(hub)/datasets--remote/data").deletingLastPathComponent()
        try fixture.write("\(hub)/notes/unrelated")
        try fixture.mount(mounted)
        try fixture.inspect(mounts: [["bind", bound.path, ""]])
        try fixture.age()
        let before = await fixture.service.scan(target)
        try fixture.write("hf-home", home + "/")
        let after = await fixture.service.scan(target, deep: true)
        #expect(before.items.totalBytes == after.items.totalBytes)
        for report in [before, after] {
            #expect(report.warnings.isEmpty && report.items.count == 2)
            #expect(Set(report.items.map(\.path)) == [local.path, shared.path])
            #expect(report.items.allSatisfy { $0.tool == "Hugging Face" && $0.protection != nil && $0.fingerprint.isEmpty })
            for excluded in [mounted.deletingLastPathComponent(), bound] {
                #expect(report.coverage.contains { $0.path == excluded.path && $0.state == .excluded })
            }
        }
    }

    @Test("A new direct model root protects an enclosing scratch item and stale transcripts")
    func staleDirectModels() async throws {
        let fixture = try Fixture()
        let model = try fixture.write("tmp/codex/job/cache/blobs/data")
        let transcript = try fixture.write("root/.codex/sessions/shared/models--demo/data.jsonl")
        let neighbor = try fixture.write("root/.codex/sessions/plain.jsonl")
        try fixture.age()
        let before = await fixture.service.scan(target)
        let scratch = try #require(before.items.first { $0.path.hasSuffix("/tmp/codex/job") })
        let stale = try #require(before.items.first { $0.path == transcript.path })
        try fixture.write("ollama-models", "tmp/codex/job/cache")
        try fixture.write("hf-hub", "root/.codex/sessions/shared")
        let after = await fixture.service.scan(target)
        #expect(Set(after.items.map(\.path)) == [scratch.path, transcript.deletingLastPathComponent().path, neighbor.path])
        #expect(after.items.filter { $0.blockedReason == nil }.map(\.path) == [neighbor.path])
        for item in [scratch, stale] {
            #expect(item.blockedReason == nil)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
        #expect(FileManager.default.fileExists(atPath: model.path))
        #expect(FileManager.default.fileExists(atPath: transcript.path))
    }

    @Test("Explicit default homes avoid duplicate scans and retain mount checks at each measured store")
    func exactDefaultHomes() async throws {
        let fixture = try Fixture()
        let probes = try fixture.write("probes", "")
        try fixture.write("defaults")
        try fixture.write("ollama-models", "root/.ollama/models/")
        try fixture.write("hf-hub", "root/.cache/huggingface/hub")
        let stores = [".codex/log", ".claude/debug", ".cache/opencode", ".cache/huggingface/hub", ".ollama/models"]
        for store in stores { try fixture.write("root/\(store)/models--demo/data") }
        try fixture.write("app/repo/AGENTS.md")
        try fixture.write("app/repo/Package.swift")
        try fixture.write("app/repo/.build/build.db")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(report.items.count == stores.count + 1)
        #expect(report.items.filter { $0.blockedReason == nil }.count == stores.count)
        let paths = try String(contentsOf: probes, encoding: .utf8).split(separator: "\n").map(String.init)
        for path in stores.map({ "root/" + $0 }) + ["app/repo/.build"] {
            #expect(paths.filter { $0 == fixture.root.path + "/" + path }.count == 1)
        }
        for name in ["Package.swift", "AGENTS.md", "turbo.json", "pyproject.toml", "worktrees"] {
            #expect(!paths.contains(fixture.root.path + "/app/repo/" + name))
        }
    }

    @Test("Relocated homes exclude nested transcripts, aliases and mounts from cleanup")
    func nestedDataHome() async throws {
        let fixture = try Fixture()
        let previous = try fixture.write("root/.codex/sessions/team/old.jsonl")
        let log = try fixture.write("root/.codex/sessions/team/opencode/log/run")
        try fixture.write("tmp/codex/job/models/hub/models--demo")
        try fixture.write("mounted/hub/checkpoints/model")
        try fixture.age()
        let before = await fixture.service.scan(target)
        let stale = try #require(before.items.first { $0.path == previous.path })
        let job = try #require(before.items.first { $0.path.hasSuffix("/tmp/codex/job") })
        try fixture.write("data-home", "root/.codex/sessions/team")
        try fixture.write("hf-home", "alias")
        try fixture.link("alias", to: fixture.root.appendingPathComponent("tmp/codex/job/models"))
        try fixture.write("torch-home", "mounted")
        try fixture.mount(fixture.root.appendingPathComponent("mounted/hub/checkpoints"))
        let report = await fixture.service.scan(target)
        #expect(report.items.map(\.path) == [log.path])
        #expect(report.items.first?.protection != nil && report.items.first?.fingerprint == "")
        for item in [stale, job] {
            #expect(item.blockedReason == nil)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: item.path))
        }
    }

    @Test("A generic override and renamed agent scratch are visible but cannot be removed")
    func customWorkspaces() async throws {
        let fixture = try Fixture()
        try fixture.write("generic")
        let unrelated = try fixture.write("workspace/tmp/old-import")
        let scratch = try fixture.write("tmp/build-agent/run/scratch/log")
        try fixture.write("tmp/build-agent/run/worktrees/project")
        let direct = try fixture.write("tmp/build-agent/scratch/log")
        let renamed = try fixture.write("tmp/claude-501-build/scratch/log")
        try fixture.write("tmp/claude-501-build/worktrees/project")
        try fixture.write("tmp/claude-501-build-2/unrelated")
        try fixture.write("tmp/build-agent/worktrees/project")
        try fixture.write("tmp/build-agent/scratch/worktrees/project")
        try fixture.write("tmp/build-agent/scratch/scratch/nested")
        try fixture.write("tmp/other/scratch/unrelated")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(Set(report.items.map(\.path)) == [
            unrelated.path, scratch.deletingLastPathComponent().path, direct.deletingLastPathComponent().path,
            renamed.deletingLastPathComponent().path,
        ])
        for item in report.items {
            #expect(item.protection != nil)
            let unmarked = AIItem(target: target, tool: item.tool, kind: item.kind, path: item.path,
                                  bytes: item.bytes, modified: item.modified, fingerprint: item.fingerprint,
                                  protection: nil)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(unmarked) }
        }
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(FileManager.default.fileExists(atPath: scratch.path))
        #expect(FileManager.default.fileExists(atPath: direct.path))
    }

    @Test("Numeric temporary workspaces include each tool once and remain read-only")
    func numberedWorkspaces() async throws {
        let fixture = try Fixture()
        let tools = ["apptec-agent-502": "AppTec Agent", "codex-501": "Codex", "claude-500": "Claude Code"]
        for folder in tools.keys {
            try fixture.write("tmp/\(folder)/scratch/output")
            try fixture.write("tmp/\(folder)/worktrees/project")
            try fixture.write("tmp/\(folder)-copy/unrelated")
        }
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.count == tools.count)
        for (folder, tool) in tools {
            let item = try #require(report.items.first { $0.path == fixture.root.path + "/tmp/" + folder })
            #expect(item.tool == tool && item.kind == .scratch)
            #expect(item.blockedReason != nil && item.fingerprint.isEmpty)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: item.path + "/scratch/output"))
        }
    }

    @Test("Tool and user homes cannot make numbered workspaces removable")
    func numberedWorkspaceHomes() async throws {
        let fixture = try Fixture()
        try fixture.write("numbered")
        let homes = [
            "codex-501": "history.jsonl",
            "apptec-agent-502": "claude/history.jsonl",
            "claude-500": "user/.codex/history.jsonl",
            "codex-503": "cache/whisper/model",
        ]
        for (group, path) in homes { try fixture.write("tmp/\(group)/\(path)") }
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.count == homes.count)
        for (group, path) in homes {
            let root = fixture.root.path + "/tmp/" + group
            let item = try #require(report.items.first { $0.path == root })
            #expect(item.blockedReason != nil && item.fingerprint.isEmpty)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: root + "/" + path))
        }
    }

    @Test("Unnumbered tool homes and nonnumeric lookalikes keep dedicated cleanup rules")
    func unnumberedWorkspaceHomes() async throws {
        let fixture = try Fixture()
        try fixture.write("unnumbered")
        let history = try fixture.write("tmp/codex-501-copy/history.jsonl")
        let session = try fixture.write("tmp/claude/projects/team/session.jsonl")
        let unrelated = try fixture.write("tmp/codex-501-copy/notes")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(Set(report.items.map(\.path)) == [history.path, session.path])
        for item in report.items {
            try await fixture.service.remove(item)
            #expect(!FileManager.default.fileExists(atPath: item.path))
        }
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test("Renamed workers in hidden and nested groups count scratch once and respect boundaries")
    func nestedWorkspaces() async throws {
        let fixture = try Fixture()
        let hidden = try fixture.write("tmp/.jobs/group/.date/run/scratch/output")
        try fixture.write("tmp/.jobs/group/.date/run/worktrees/project")
        let visible = try fixture.write("tmp/jobs/tool/run/scratch/output")
        try fixture.write("tmp/jobs/tool/run/worktrees/project")
        try fixture.write("tmp/jobs/tool/run/scratch/nested/scratch/output")
        try fixture.write("tmp/jobs/tool/run/scratch/nested/worktrees/project")
        try fixture.write("tmp/jobs/tool/run/worktrees/repo/scratch/output")
        try fixture.write("tmp/jobs/tool/run/worktrees/repo/worktrees/project")
        try fixture.write("tmp/other/only/scratch/unrelated")
        try fixture.write("tmp/mounted/group/run/worktrees/project")
        let mounted = try fixture.write("tmp/mounted/group/run/scratch/output")
        try fixture.mount(mounted.deletingLastPathComponent())
        try fixture.link("tmp/alias", to: fixture.root.appendingPathComponent("tmp/.jobs"))
        try fixture.write("tmp/linked/scratch/output")
        try fixture.link("tmp/linked/worktrees", to: fixture.root.appendingPathComponent("tmp/jobs"))
        try fixture.age()
        let report = await fixture.service.scan(target)
        let paths = [hidden, visible].map { $0.deletingLastPathComponent().path }
        #expect(report.items.map(\.path).sorted() == paths.sorted())
        for item in report.items {
            #expect(item.blockedReason != nil && item.fingerprint.isEmpty)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
        for file in [hidden, visible, mounted] { #expect(FileManager.default.fileExists(atPath: file.path)) }
    }

    @Test("A mounted worker does not hide separate local scratch in the same group")
    func mountedWorkerSiblings() async throws {
        let fixture = try Fixture()
        for name in ["local", "mounted", "partial", "linked"] {
            try fixture.write("tmp/jobs/\(name)/worktrees/project")
            try fixture.write("tmp/jobs/\(name)/scratch/output")
        }
        let local = fixture.root.appendingPathComponent("tmp/jobs/local/scratch")
        let mounted = fixture.root.appendingPathComponent("tmp/jobs/mounted")
        try fixture.mount(mounted)
        let nested = try fixture.write("tmp/jobs/partial/scratch/volume/entry").deletingLastPathComponent()
        let worktrees = fixture.root.appendingPathComponent("tmp/jobs/linked/worktrees")
        try fixture.inspect(mounts: [["volume", nested.path, "partial"], ["bind", worktrees.path, ""]])
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(report.items.map(\.path) == [local.path])
        #expect(report.items.first?.protection != nil && report.items.first?.fingerprint == "")
        for excluded in [mounted, nested, worktrees] {
            #expect(report.coverage.contains { $0.path == excluded.path && $0.state == .excluded })
        }
    }

    @Test("The temporary search reports its depth limit without losing measured workspaces")
    func workspaceDepthLimit() async throws {
        let fixture = try Fixture()
        let group = "tmp/one/two/three/four/five/six"
        let measured = try fixture.write(group + "/scratch/output")
        try fixture.write(group + "/worktrees/project")
        try fixture.write(group + "/seven/scratch/output")
        try fixture.write(group + "/seven/worktrees/project")
        let report = await fixture.service.scan(target)
        #expect(report.items.map(\.path) == [measured.deletingLastPathComponent().path])
        #expect(report.warnings.contains { $0.contains("limit") })
    }

    @Test("Partial folder metadata counts only measured entries and cannot authorize removal")
    func partialAggregate() async throws {
        let fixture = try Fixture()
        let readable = try fixture.write("tmp/apptec-agent/partial/readable")
        let skipped = try fixture.write("tmp/apptec-agent/partial/other")
        let folder = readable.deletingLastPathComponent()
        try fixture.age()
        var bytes: Int64 = 0
        for entry in [folder, readable] {
            var info = stat()
            try #require(lstat(entry.path, &info) == 0)
            bytes += info.st_blocks * 512
        }
        let report = await fixture.service.scan(target)
        #expect(!report.warnings.isEmpty)
        let item = try #require(report.items.first { $0.path == folder.path })
        #expect(item.bytes == bytes)
        #expect(item.blockedReason != nil && item.fingerprint.isEmpty)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        for file in [readable, skipped] { #expect(FileManager.default.fileExists(atPath: file.path)) }
    }

    @Test("Recursive sessions never absorb a nested agent home")
    func nestedHome() async throws {
        let fixture = try Fixture()
        let backup = try fixture.write("root/.codex/sessions/codex/db-backups/recovery.jsonl")
        let history = try fixture.write("root/.codex/sessions/codex/history.jsonl")
        try fixture.age()
        let before = await fixture.service.scan(target)
        let selected = try #require(before.items.first { $0.path == backup.path })
        try fixture.write("nested")
        let after = await fixture.service.scan(target)
        let protected = try #require(after.items.first { $0.path == backup.path })
        #expect(protected.protection != nil)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(selected) }
        let eligible = try #require(after.items.first { $0.path == history.path })
        try await fixture.service.remove(eligible)
        #expect(!FileManager.default.fileExists(atPath: history.path))
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }

    @Test("Using a temporary directory as tool home keeps credentials outside cleanup")
    func temporaryToolHome() async throws {
        let fixture = try Fixture()
        try fixture.write("temporary")
        try fixture.write("tmp/codex/auth.json")
        let session = try fixture.write("tmp/codex/sessions/old.jsonl")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.map(\.path) == [session.path])
    }

    @Test("Aliases to a nested tool home protect its enclosing workspace")
    func aliasedToolHome() async throws {
        let fixture = try Fixture()
        let credential = try fixture.write("tmp/codex/run/settings/auth.json")
        try fixture.link("codex state", to: credential.deletingLastPathComponent())
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.isEmpty)
        #expect(report.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/codex state") })
    }

    @Test("Credential and configuration markers protect old scratch without a home override")
    func orphanedCredentials() async throws {
        let fixture = try Fixture()
        let credential = try fixture.write("tmp/codex/auth.json")
        let nested = try fixture.write("tmp/claude/project/.credentials.json")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.count == 2)
        for item in report.items {
            #expect(item.protection != nil)
            #expect(item.bytes > 0)
            #expect(item.modified == Date(timeIntervalSince1970: 1_600_000_000))
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
        #expect(FileManager.default.fileExists(atPath: credential.path))
        #expect(FileManager.default.fileExists(atPath: nested.path))
    }

    @Test("Nested stores and recovery directories protect their enclosing scratch folders")
    func nestedStores() async throws {
        let fixture = try Fixture()
        let stores = try [
            fixture.write("tmp/apptec-agent/state/.codex/state_5.sqlite"),
            fixture.write("tmp/apptec-agent/journal/.local/share/opencode/opencode.db-wal"),
            fixture.write("tmp/apptec-agent/copied/session-store.db"),
            fixture.write("tmp/apptec-agent/gemini/.gemini/tmp/project/checkpoint"),
            fixture.write("tmp/apptec-agent/recovery/.claude/file-history/recovery"),
        ]
        let ordinary = try fixture.write("tmp/apptec-agent/ordinary/db-backups/copy")
        try fixture.age()
        let report = await fixture.service.scan(target)
        let safe = try #require(report.items.first { $0.path.hasSuffix("/ordinary") })
        let protected = report.items.filter { $0.id != safe.id }
        #expect(protected.count == stores.count)
        for item in protected {
            #expect(item.blockedReason != nil && item.fingerprint.isEmpty)
            await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        }
        try await fixture.service.remove(safe)
        #expect(!FileManager.default.fileExists(atPath: ordinary.path))
        for store in stores { #expect(FileManager.default.fileExists(atPath: store.path)) }
    }

    @Test("Recursive sessions preserve nested recovery data and leave unrelated transcripts eligible")
    func nestedSessionBackup() async throws {
        let fixture = try Fixture()
        let backup = try fixture.write("root/.codex/sessions/year/.codex/db-backups/copy.jsonl")
        let ordinary = try fixture.write("root/.codex/sessions/year/db-backups/copy.jsonl")
        try fixture.age()
        let report = await fixture.service.scan(target)
        let protected = try #require(report.items.first { $0.path == backup.path })
        #expect(protected.blockedReason != nil && protected.fingerprint.isEmpty)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(protected) }
        let item = try #require(report.items.first { $0.path == ordinary.path })
        try await fixture.service.remove(item)
        #expect(!FileManager.default.fileExists(atPath: ordinary.path))
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }

    @Test("An ordinary home, linked config, mounted cache or directory posing as history is skipped")
    func unsafeHomes() async throws {
        let fixture = try Fixture()
        try fixture.write("unsafe")
        try fixture.write("custom user/tmp/work")
        try fixture.write("custom user/history.jsonl")
        try fixture.write("root/.codex/history.jsonl/nested")
        try fixture.write("linked/debug/log")
        try fixture.link("claude state", to: fixture.root.appendingPathComponent("linked"))
        try fixture.write("caches/opencode/saved")
        try fixture.mount(fixture.root.appendingPathComponent("caches"))
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.isEmpty)
        #expect(report.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/claude state") })
        #expect(report.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/caches") })
    }

    @Test("Git ancestors introduced after scanning protect sessions from removal")
    func gitAncestors() async throws {
        let fixture = try Fixture()
        let transcript = try fixture.write("root/.codex/sessions/year/test.jsonl")
        try fixture.write("custom user/.git")
        try fixture.write("custom user/.codex/cache/saved")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.map(\.path) == [transcript.path])
        let item = try #require(report.items.first)
        try fixture.write("root/.codex/.git")
        await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        let refreshed = await fixture.service.scan(target)
        #expect(refreshed.items.isEmpty)
        #expect(refreshed.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/.codex/sessions") })
        #expect(AIHistory.complete(refreshed))
        #expect(FileManager.default.fileExists(atPath: transcript.path))
    }

    @Test("A partial directory listing aborts removal before deleting any entries")
    func incompleteManifest() async throws {
        let fixture = try Fixture()
        let first = try fixture.write("tmp/apptec-agent/run/first")
        let second = try fixture.write("tmp/apptec-agent/run/second")
        try fixture.age()
        let report = await fixture.service.scan(target)
        let item = try #require(report.items.first)
        try fixture.write("incomplete")
        await #expect(throws: (any Error).self) { try await fixture.service.remove(item) }
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
    }

    @Test("Worktrees stay protected and files added after verification survive")
    func manifest() async throws {
        let fixture = try Fixture()
        let checked = try fixture.write("tmp/apptec-agent/run/scratch/checked")
        let project = try fixture.write("tmp/apptec-agent/run/worktrees/project/data")
        let sibling = try fixture.write("tmp/apptec-agent/run/notes")
        try fixture.age()
        let report = await fixture.service.scan(target)
        #expect(report.items.count == 2)
        let scratch = try #require(report.items.first { $0.path.hasSuffix("/run/scratch") })
        let worktrees = try #require(report.items.first { $0.path.hasSuffix("/run/worktrees") })
        #expect(scratch.blockedReason == nil && worktrees.blockedReason != nil)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(worktrees) }
        try fixture.script("bin/sha256sum", #"""
        digest=$(/usr/bin/shasum -a 256) || exit 1
        printf 'new' > "$fixture/tmp/apptec-agent/run/scratch/new" || exit 1
        printf '%s\n' "$digest"
        """#)
        await #expect(throws: (any Error).self) { try await fixture.service.remove(scratch) }
        #expect(!FileManager.default.fileExists(atPath: checked.path))
        let survivor = checked.deletingLastPathComponent().appendingPathComponent("new")
        #expect(FileManager.default.fileExists(atPath: survivor.path))
        #expect(FileManager.default.fileExists(atPath: project.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
    }

    @Test("A missing CLI, truncated frames, timeout and cancellation surface failures")
    func failurePaths() async throws {
        let fixture = try Fixture()
        let service = DockerAIService(executable: fixture.root.appendingPathComponent("missing"))
        await #expect(throws: (any Error).self) { try await service.containers() }
        try fixture.script("docker", "if [ \"$1\" = context ]; then echo unix:///test; else printf '0\\0001\\000'; fi")
        let report = await fixture.service.scan(target)
        #expect(!report.warnings.isEmpty && report.items.isEmpty)
        try fixture.script("docker", "exec sleep 10")
        let fast = DockerAIService(executable: fixture.cli, timeout: .milliseconds(100))
        await #expect(throws: (any Error).self) { try await fast.containers() }
        let task = Task { try await fixture.service.containers() }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("An interrupted inventory preserves complete batches without authorizing removal",
          arguments: ["timeout", "overflow", "failure", "truncated", "corrupt", "bad batch", "open", "mismatch"])
    func interruptedInventory(_ reason: String) async throws {
        let fixture = try Fixture()
        let first = "/root/.codex/sessions/one.jsonl"
        let second = "/root/.codex/sessions/two.jsonl"
        let row = "1 2 81a4 1 8 5 1600000000 1600000000\n"
        let complete = "0\02\0\(first)\0\(second)\0\(row)\(row)\0workspace\0/app\0"
        var tail = "0\01\0/root/.codex/sessions/unfinished.jsonl\0\(row)"
        switch reason {
        case "timeout": try fixture.write("stall")
        case "failure":
            try fixture.write("failure")
            tail = "quick\0/app\0end\0"
        case "open": tail = "end\0"
        case "mismatch": tail = "deep\0/src\0end\0"
        case "corrupt": tail += "bad row\n\0end\0"
        case "bad batch":
            tail = "0\02\0/root/.codex/sessions/unpaired.jsonl\0\(first)\0\(row)bad row\n\0end\0"
        default: break
        }
        try fixture.write("batches", complete + tail)
        // Allow the fake CLI to start under concurrent XCTest load. Only the
        // explicit stall fixture should exercise the deadline.
        let service = DockerAIService(executable: fixture.cli, timeout: .seconds(reason == "timeout" ? 4 : 20),
                                      inventoryLimit: reason == "overflow" ? complete.utf8.count + 2 : 4096)
        let report = await service.scan(target)
        #expect(report.items.map(\.path) == [first, second])
        #expect(report.items.allSatisfy { $0.bytes == 4096 && $0.blockedReason != nil && $0.fingerprint.isEmpty })
        #expect(!report.warnings.isEmpty)
        let limited = reason == "timeout" || reason == "overflow"
        #expect(report.coverage.last?.state == (limited ? .limited : .unavailable))
        #expect(report.coverage.last?.path == (reason == "failure" ? target.name : "/app"))
        for item in report.items {
            await #expect(throws: (any Error).self) { try await service.remove(item) }
        }
    }

    @Test("Stopping a workspace scan preserves completed rows and identifies the unfinished root")
    @MainActor
    func stoppedWorkspace() async throws {
        let fixture = try Fixture()
        try fixture.write("mac/.codex/history.jsonl")
        let mac = MacAIService(home: fixture.root.appendingPathComponent("mac").path, temporaryDirectories: []) {
            _ in Issue.record("Unexpected Mac cleanup")
        }
        let workspace = AIWorkspace(mac: mac, docker: fixture.service)
        let first = "/root/.codex/sessions/one.jsonl"
        let finished = "0\01\0\(first)\01 2 81a4 1 8 5 1600000000 1600000000\n\0"
        // Exceed pipe capacity so the reader has consumed the first batch before the CLI signals.
        try fixture.write("batches", finished + "workspace\0/src\0!0\01\0/src/unfinished\0"
                          + String(repeating: "x", count: 1024 * 1024))
        try fixture.write("stall")
        workspace.start()
        let signal = fixture.root.appendingPathComponent("waiting")
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: signal.path) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        workspace.stop()
        while workspace.busy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!workspace.busy && workspace.cancelled)
        #expect(workspace.lastScan == nil && workspace.preferences.history.samples.isEmpty)
        let report = try #require(workspace.reports[target])
        #expect(report.items.map(\.path) == [first])
        #expect(report.items.first?.fingerprint == "" && report.items.first?.protection != nil)
        #expect(report.coverage.last?.path == "/src" && report.coverage.last?.state == .limited)
        #expect(report.warnings.first?.contains("stopped") == true)
        workspace.select(report.items, enabled: true)
        #expect(workspace.chosen.isEmpty)

        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("stall"))
        try fixture.write("batches", finished + "end\0")
        for location in [AITarget.mac, target] {
            workspace.retry(location)
            let limit = ContinuousClock.now + .seconds(10)
            while workspace.busy && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
            try #require(!workspace.busy)
            if location == .mac {
                #expect(workspace.cancelled && !workspace.shareReport.complete)
                #expect(workspace.preferences.history.samples.isEmpty)
            }
        }
        #expect(!workspace.cancelled && workspace.shareReport.complete)
        #expect(workspace.lastScan != nil)
        #expect(workspace.preferences.history.samples.count == 2)
        #expect(workspace.reports[target]?.items.first?.blockedReason == nil)
    }

    @Test("Unsupported Linux names leave following coverage and session metadata aligned")
    func unsupportedNames() async throws {
        let fixture = try Fixture()
        var stream = Data("workspace\0/src\0".utf8)
        for tag in ["checked", "skip", "denied"] {
            stream.append(contentsOf: "\(tag)\0/src/".utf8)
            stream.append(contentsOf: [0xff, 0])
        }
        let valid = "/src/repo/.codex/sessions/valid.jsonl"
        stream.append(contentsOf: "!0\02\0/src/".utf8)
        stream.append(0xff)
        stream.append(contentsOf: "\0\(valid)\01 2 81a4 1 8 5 1600000000 1600000000\n".utf8)
        stream.append(contentsOf: "1 3 81a4 1 16 5 1600000000 1600000000\n\0deep\0/src\0end\0".utf8)
        try stream.write(to: fixture.root.appendingPathComponent("batches"))
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.items.map(\.path) == [valid])
        #expect(report.items.first?.bytes == 8192 && report.items.first?.fingerprint == "")
        #expect(report.warnings.count == 1 && report.warnings.first?.contains("UTF-8") == true)
        #expect(report.coverage.last?.path == "/src" && report.coverage.last?.state == .checked)
        #expect(!AIHistory.complete(report))
    }

    @Test("The decoder handles batch and metadata boundaries across pipe reads")
    func largeBatch() async throws {
        let fixture = try Fixture()
        let paths = (0..<3000).map { "/root/.codex/sessions/\($0).jsonl" }
        let records = paths.indices.map { "1 \($0) 81a4 1 \($0) 5 1600000000 1600000000\n" }
        try fixture.write("batches", "0\0\(paths.count)\0" + paths.joined(separator: "\0") + "\0" +
                          records.joined() + "\0end\0")
        let report = await fixture.service.scan(target)
        #expect(report.warnings.isEmpty)
        #expect(report.items.map(\.path) == paths)
        #expect(report.items.last?.bytes == Int64(2999 * 512))
        #expect(report.items.allSatisfy { $0.blockedReason == nil && !$0.fingerprint.isEmpty })
    }

    // Execute the production script over private fixtures only. The CLI double
    // redirects Linux roots and adapts BSD stat, without contacting a daemon.
    private final class Fixture: Sendable {
        let root: URL
        var cli: URL { root.appendingPathComponent("docker") }
        var service: DockerAIService { DockerAIService(executable: cli) }

        init() throws {
            guard let real = realpath(FileManager.default.temporaryDirectory.path, nil) else {
                throw CocoaError(.fileNoSuchFile)
            }
            defer { free(real) }
            root = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("DockerAI-\(UUID().uuidString)")
            try write("endpoint", "unix:///fixture.sock\n")
            try mount(nil)
            try script("bin/stat", #"shift 2; exec /usr/bin/stat -f '%d %i %Xp %l %b %z %m %c' "$@""#)
            try script("bin/sha256sum", "exec /usr/bin/shasum -a 256")
            try script("bin/find", #"""
            case "$1" in
                "$fixture"/*) ;;
                ./*) case "$PWD" in "$fixture"/*) ;; *) exit 7 ;; esac ;;
                *) exit 7 ;;
            esac
            if [ -f "$fixture/find-roots" ]; then
                for path do
                    [ "$path" != -xdev ] || break
                    printf '%s\n' "$path" >> "$fixture/find-roots"
                done
            fi
            if [ -f "$fixture/guard-mounts" ]; then
                case "$1" in
                    "$fixture/root/.codex"/*|"$fixture/custom user/.claude"/*|"$fixture/root/.ollama"/*)
                        touch "$fixture/mount-read"; exit 7 ;;
                esac
            fi
            if [ -f "$fixture/incomplete" ] && [ "$3" = -depth ]; then
                printf '%s\0' "$1/first"
                exit 1
            fi
            if [ "$1" = "$fixture/tmp/apptec-agent/partial" ]; then
                stat -c "$fmt" "$1" "$1/readable"
                exit 1
            fi
            exec /usr/bin/find "$@"
            """#)
            try script("docker", #"""
            export fixture=$(cd -P "${0%/*}" && pwd -P)
            if [ -f "$fixture/diagnostics" ]; then echo "sample diagnostic" >&2; fi
            if [ "$1" = context ]; then cat "$fixture/endpoint"; exit; fi
            [ "$1" = --host ] && [ "$2" = unix:///fixture.sock ] || exit 1
            if [ "$3" = ps ]; then
                [ "$4" = --no-trunc ] || exit 1
                echo '["\#(DockerAIServiceTests.id)","sample","linux"]'
                exit
            fi
            if [ "$3" = inspect ]; then
                [ "$4" = --type ] && [ "$5" = container ] && [ "$6" = --format ] &&
                    [ "$8" = "\#(DockerAIServiceTests.id)" ] || exit 1
                case "$7" in *Source*|*Config.Env*) exit 1 ;; esac
                if [ -f "$fixture/inspection" ]; then cat "$fixture/inspection"; else echo '""'; fi
                exit
            fi
            [ "$3" = exec ] && [ "$4" = "\#(DockerAIServiceTests.id)" ] &&
                [ "$5" = /bin/sh ] && [ "$6" = -c ] || exit 1
            if [ -f "$fixture/batches" ]; then
                cat "$fixture/batches"
                if [ -f "$fixture/stall" ]; then touch "$fixture/waiting"; exec sleep 10; fi
                [ ! -f "$fixture/failure" ] || exit 1
                exit 0
            fi
            shift 6
            export HOME="$fixture/custom user"
            export CODEX_HOME="$fixture/codex state" CLAUDE_CONFIG_DIR="$fixture/claude state"
            export XDG_CACHE_HOME="$fixture/caches"
            HF_HOME= TORCH_HOME= XDG_DATA_HOME= HF_HUB_CACHE= OLLAMA_MODELS=
            export COPILOT_HOME= VLLM_CACHE_ROOT= OPENCLAW_STATE_DIR=
            if [ -f "$fixture/copilot-home" ]; then COPILOT_HOME="$fixture/$(cat "$fixture/copilot-home")"; fi
            if [ -f "$fixture/vllm-cache" ]; then VLLM_CACHE_ROOT="$fixture/$(cat "$fixture/vllm-cache")"; fi
            if [ -f "$fixture/openclaw-state" ]; then OPENCLAW_STATE_DIR="$fixture/$(cat "$fixture/openclaw-state")"; fi
            if [ -f "$fixture/hf-home" ]; then HF_HOME="$fixture/$(cat "$fixture/hf-home")"; fi
            if [ -f "$fixture/torch-home" ]; then TORCH_HOME="$fixture/$(cat "$fixture/torch-home")"; fi
            if [ -f "$fixture/data-home" ]; then XDG_DATA_HOME="$fixture/$(cat "$fixture/data-home")"; fi
            if [ -f "$fixture/hf-hub" ]; then HF_HUB_CACHE="$fixture/$(cat "$fixture/hf-hub")"; fi
            if [ -f "$fixture/ollama-models" ]; then OLLAMA_MODELS="$fixture/$(cat "$fixture/ollama-models")"; fi
            export HF_HOME TORCH_HOME XDG_DATA_HOME HF_HUB_CACHE OLLAMA_MODELS
            if [ -f "$fixture/defaults" ]; then
                HOME="$fixture/root/"
                CODEX_HOME="$HOME.codex/"
                CLAUDE_CONFIG_DIR="$HOME.claude"
                XDG_CACHE_HOME="$HOME.cache/"
            fi
            if [ -f "$fixture/unsafe" ]; then CODEX_HOME=$HOME; fi
            if [ -f "$fixture/generic" ]; then CODEX_HOME="$fixture/workspace"; fi
            if [ -f "$fixture/temporary" ]; then CODEX_HOME="$fixture/tmp/codex"; fi
            if [ -f "$fixture/nested" ]; then CODEX_HOME="$fixture/root/.codex/sessions/codex"; fi
            if [ -f "$fixture/numbered" ]; then
                CODEX_HOME="$fixture/tmp/codex-501"
                CLAUDE_CONFIG_DIR="$fixture/tmp/apptec-agent-502/claude"
                HOME="$fixture/tmp/claude-500/user"
                XDG_CACHE_HOME="$fixture/tmp/codex-503/cache"
            fi
            if [ -f "$fixture/unnumbered" ]; then
                CODEX_HOME="$fixture/tmp/codex-501-copy"
                CLAUDE_CONFIG_DIR="$fixture/tmp/claude"
            fi
            body=$(printf '%s' "$1" | sed -e 's|/proc/self/mountinfo|$fixture/mountinfo|g' \
                -e 's|/tmp|$fixture/tmp|g' -e 's|/root|$fixture/root|g' -e 's|/home|$fixture/home|g' \
                -e 's|/workspace|$fixture/workspace|g' -e 's|/projects|$fixture/projects|g' \
                -e 's| /app| $fixture/app|g' -e 's| /src| $fixture/src|g' -e 's| /code| $fixture/code|g' \
                -e 's|PATH=/bin|PATH=$fixture/bin:/bin|')
            if [ -f "$fixture/probes" ]; then
                body=$(printf '%s' "$body" | sed 's@^unmounted() {@unmounted() { echo "$1" >> "$fixture/probes";@')
            fi
            if [ -f "$fixture/no-checksum" ]; then
                body=$(printf '%s' "$body" | sed 's/sha256sum/opendisk-missing-sha256sum/g')
            fi
            if [ -f "$fixture/model-limit" ]; then
                body=$(printf '%s' "$body" | sed 's/models_remaining=4096/models_remaining=1/')
            fi
            if [ -f "$fixture/project-limit" ]; then
                body=$(printf '%s' "$body" | sed 's/|| remaining=4096/|| remaining=2/')
            fi
            if [ -f "$fixture/store-limit" ]; then
                body=$(printf '%s' "$body" | sed 's/split_remaining=4096/split_remaining=1/')
            fi
            if [ -f "$fixture/editor-limit" ]; then
                body=$(printf '%s' "$body" | sed 's/editor_remaining=4096/editor_remaining=1/')
            fi
            if [ -f "$fixture/agent-limit" ]; then
                body=$(printf '%s' "$body" | sed 's/agent_remaining=4096/agent_remaining=1/')
            fi
            shift
            exec /bin/sh -c "$body" "$@"
            """#)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func write(_ relative: String, _ text: String = "fixture") throws -> URL {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }

        func script(_ path: String, _ body: String) throws {
            let url = try write(path, "#!/bin/sh\n\(body)\n")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }

        func mount(_ url: URL?) throws {
            var info = "1 0 0:1 / / rw - overlay overlay rw\n"
            if let url {
                let point = url.path.replacingOccurrences(of: " ", with: "\\040")
                info += "2 1 0:1 / \(point) rw - ext4 sample rw\n"
            }
            try write("mountinfo", info)
        }

        func inspect(workingDirectory: URL? = nil, mounts: [[String]] = []) throws {
            let encoder = JSONEncoder()
            let rows = try [encoder.encode(workingDirectory?.path ?? "")] + mounts.map { try encoder.encode($0) }
            try write("inspection", rows.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n"))
        }

        func link(_ path: String, to destination: URL) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: destination)
        }

        func age() throws {
            let old = Date(timeIntervalSince1970: 1_600_000_000)
            let files = FileManager.default.enumerator(atPath: root.path)
            while let relative = files?.nextObject() as? String {
                let url = root.appendingPathComponent(relative)
                if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { continue }
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
        }
    }
}
