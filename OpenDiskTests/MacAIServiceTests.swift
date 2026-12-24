import Foundation
import SQLite3
import Testing
@testable import OpenDisk

@Suite("Mac AI cleanup")
struct MacAIServiceTests {
    private let old = Date(timeIntervalSince1970: 1_600_000_000)

    private func withFixture(_ body: (URL, MacAIService) async throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("MacAITests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let service = MacAIService(home: root.path, temporaryDirectories: [root.path], deepRoots: [root.path]) { url in
            try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("Trashed"))
        }
        try await body(root, service)
    }

    @Test("Build caches need a project marker and a corresponding build manifest and stay protected")
    func projectCaches() async throws {
        try await withFixture { root, service in
            try write(root, "repo/AGENTS.md")
            try write(root, "repo/Package.swift")
            let cache = try write(root, "repo/.build/build.db")
            try write(root, "repo/.turbo/unrelated")
            try write(root, "plain/Package.swift")
            try write(root, "plain/.build/build.db")
            let report = await service.scan(deep: true)
            let item = try #require(report.items.first)
            #expect(report.items.count == 1)
            #expect(item.path == cache.deletingLastPathComponent().path)
            #expect(item.project == "repo" && item.blockedReason != nil)
        }
    }

    @Test("Project instructions count only in the right folders, including during removal rechecks")
    func nestedProjectMarkers() async throws {
        try await withFixture { root, service in
            try write(root, ".claude/rules/personal.md")
            let plain = try write(root, "plain/.codex/history.jsonl")
            try write(root, "plain/.github/README.md")
            try write(root, "plain/Package.swift")
            try write(root, "plain/.build/build.db")
            let paths = ["first/.github/copilot-instructions.md", "second/.claude/rules/swift.md"]
            for project in ["first", "second"] {
                try write(root, "\(project)/.codex/history.jsonl")
                try write(root, "\(project)/Package.swift")
                try write(root, "\(project)/.build/build.db")
            }
            let before = await service.scan(deep: true)
            #expect(before.items.count == 3 && before.items.allSatisfy { $0.blockedReason == nil })
            for path in paths { try write(root, path) }
            let after = await service.scan(deep: true)
            #expect(after.items.count == 5)
            #expect(after.items.filter { $0.protection == nil }.map(\.path) == [plain.path])
            for project in ["first", "second"] {
                let items = after.items.filter { $0.project == project }
                #expect(Set(items.map(\.tool)) == ["Codex", "Swift build"])
            }
            for item in before.items where item.path != plain.path {
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
        }
    }

    @Test("Python project caches require both AI instructions and a local pyproject.toml",
          arguments: [".mypy_cache", ".ruff_cache"])
    func pythonProjectCaches(_ name: String) async throws {
        try await withFixture { root, service in
            let projects = root.appendingPathComponent("projects")
            let manifest = try write(projects, "python/pyproject.toml")
            try write(projects, "python/AGENTS.override.md")
            let cache = try write(projects, "python/\(name)/result").deletingLastPathComponent()
            for other in ["plain", "missing", "linked"] { try write(projects, "\(other)/\(name)/unrelated") }
            try write(projects, "plain/pyproject.toml")
            try write(projects, "missing/CLAUDE.local.md")
            try write(projects, "missing/requirements.txt")
            try write(projects, "linked/.github/prompts/team.prompt.md")
            try FileManager.default.createSymbolicLink(at: projects.appendingPathComponent("linked/pyproject.toml"),
                                                       withDestinationURL: manifest)
            let deep = await service.scan(deep: true)
            let chosen = await service.scanFolders([projects.path])
            for report in [deep, chosen] {
                #expect(report.items.map(\.path) == [cache.path])
                let item = try #require(report.items.first)
                #expect(item.kind == .caches && item.project == "python" && item.protection != nil)
                #expect(item.discovery?.contains("pyproject.toml") == true)
            }
        }
    }

    @Test("Nested project instructions protect related sessions and identify the containing project")
    func projectInstructionVariants() async throws {
        try await withFixture { root, service in
            let instructions = [
                "anthropic/.claude/CLAUDE.md", "windsurf/.windsurf/rules/team.md",
                "cline/.clinerules/team.md", "github/.github/instructions/swift.instructions.md",
                "prompts/.github/prompts/team.prompt.md", "agents/.github/agents/team.agent.md",
                "override/AGENTS.override.md", "local/CLAUDE.local.md"
            ]
            try write(root, ".claude/CLAUDE.md")
            try write(root, "plain/.windsurf/rules")
            try write(root, "plain/.github/instructions.md")
            try write(root, "plain/.github/prompts")
            try write(root, "plain/.github/agents-old/team.agent.md")
            let plain = try write(root, "plain/.codex/history.jsonl")
            let projects = instructions.map { String($0.prefix { $0 != "/" }) }
            for project in projects {
                try write(root, "\(project)/.codex/history.jsonl")
                try write(root, "\(project)/Package.swift")
                try write(root, "\(project)/.build/cache")
            }
            let before = await service.scan(deep: true)
            try #require(before.items.count == projects.count + 1 && before.items.allSatisfy { $0.blockedReason == nil })
            for path in instructions { try write(root, path) }
            let claude = try write(root, "anthropic/.claude/projects/team/message.jsonl")
            let after = await service.scan(deep: true)
            #expect(after.items.count == 2 * projects.count + 2)
            #expect(after.items.filter { $0.protection == nil }.map(\.path) == [plain.path])
            #expect(after.items.first { $0.path == claude.path }?.project == "anthropic")
            for project in projects {
                #expect(after.items.contains { $0.project == project && $0.tool == "Swift build" })
            }
            for item in before.items where item.path != plain.path {
                await #expect(throws: (any Error).self) { try await service.remove(item) }
                #expect(FileManager.default.fileExists(atPath: item.path))
            }
        }
    }

    @Test("Instructions in a transcript tree protect only that project's branch, including on recheck")
    func projectsInTranscriptTrees() async throws {
        try await withFixture { root, service in
            let sessions = root.appendingPathComponent(".codex/sessions")
            let nested = try write(sessions, "example/year/data.jsonl")
            let direct = try write(sessions, "example/data.jsonl")
            let sibling = try write(sessions, "ordinary/data.jsonl")
            let deep = try write(sessions, "example/child/data.jsonl")
            let before = await service.scan()
            try #require(before.items.count == 4 && before.items.allSatisfy { $0.blockedReason == nil })
            try write(sessions, "example/.github/instructions/project.instructions.md")
            try write(sessions, "example/child/AGENTS.md")
            for mode in [false, true] {
                let report = await service.scan(deep: mode)
                #expect(report.items.count == 4 && report.warnings.isEmpty)
                #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [sibling.path])
                #expect(Set(report.items.filter { $0.project == "example" }.map(\.path)) == [nested.path, direct.path])
                #expect(report.items.first { $0.path == deep.path }?.project == "child")
            }
            for item in before.items where item.path != sibling.path {
                await #expect(throws: (any Error).self) { try await service.remove(item) }
                #expect(FileManager.default.fileExists(atPath: item.path))
            }
        }
    }

    @Test("Project folders group relocated Claude transcripts and Cursor data without changing eligibility")
    func projectFolders() async throws {
        try await withFixture { root, _ in
            let custom = root.appendingPathComponent("custom")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["CLAUDE_CONFIG_DIR": custom.path]) { _ in
                Issue.record("A configured or editor project reached Trash.")
            }
            let a = try write(custom, "projects/alpha/session.jsonl")
            let b = try write(custom, "projects/beta/session/subagents/worker.jsonl")
            let loose = try write(custom, "projects/loose.jsonl")
            let editor = try write(root, ".cursor/projects/beta/data").deletingLastPathComponent()
            let normal = try write(root, ".claude/projects/alpha/message.jsonl")
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.items.count == 5 && report.warnings.isEmpty)
                #expect(Set(report.items.filter { $0.project == "alpha" }.map(\.path)) == [a.path, normal.path])
                #expect(Set(report.items.filter { $0.project == "beta" }.map(\.path)) == [b.path, editor.path])
                #expect(report.items.filter { $0.project == nil }.map(\.path) == [loose.path])
                #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [normal.path])
            }
        }
    }

    @Test("Every catalog root reaches the Mac inventory exactly once in both modes")
    func catalogCoverage() async throws {
        try await withFixture { root, service in
            var expected: [String: AIRule] = [:]
            for rule in AIRule.homeRules + AIRule.macRules + AIRule.projectRules + AIRule.temporaryRules {
                let suffix = switch rule.layout {
                case .file: ""
                case .files: "/year/session.jsonl"
                case .children, .directory: "/data"
                }
                let file = try write(root, rule.relativePath + suffix)
                let path = rule.layout == .directory ? file.deletingLastPathComponent().path : file.path
                expected[path] = rule
            }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.warnings.isEmpty)
                #expect(report.items.count == expected.count)
                #expect(Set(report.items.map(\.path)) == Set(expected.keys))
                for item in report.items {
                    let rule = try #require(expected[item.path])
                    #expect(item.tool == rule.tool && item.kind == rule.kind)
                    #expect(item.bytes == 4096)
                    #expect((item.protection != nil) == rule.reviewOnly)
                }
            }
        }
    }

    @Test("Editor workspaces report chat data without the surrounding project state or duplicate deep matches")
    func editorChatStorage() async throws {
        try await withFixture { root, service in
            let support = root.appendingPathComponent("Library/Application Support")
            let folders = [
                "Code/User/workspaceStorage/abc/chatSessions",
                "Code - Insiders/User/workspaceStorage/no-workspace/chatEditingSessions",
                "Cursor/User/workspaceStorage/xyz/chatSessions",
                "Windsurf/User/workspaceStorage/xyz/chatEditingSessions",
                "Code/User/workspaceStorage/abc/GitHub.copilot-chat/transcripts",
                "Code/User/workspaceStorage/def/github.copilot-chat/debug-logs",
                "Code/User/workspaceStorage/def/github.copilot-chat/chat-session-resources",
                "Code/User/globalStorage/emptyWindowChatSessions"
            ]
            var expected = try folders.map { try write(support, $0 + "/data").deletingLastPathComponent().path }
            let server = root.appendingPathComponent(".vscode-server/data/User/workspaceStorage/abc")
            let insiders = root.appendingPathComponent(".vscode-server-insiders/data/User/workspaceStorage/def")
            let cursor = root.appendingPathComponent(".cursor-server/data/User")
            let session = try write(server, "chatSessions/data").deletingLastPathComponent()
            let edits = try write(insiders, "chatEditingSessions/data").deletingLastPathComponent()
            let archived = try write(root, ".copilot/history-session-state/previous/events.jsonl").deletingLastPathComponent()
            let chat = try write(cursor, "workspaceStorage/id/chatSessions/message").deletingLastPathComponent()
            let tasks = "globalStorage/kilocode.kilo-code/tasks"
            let task = try write(cursor, "\(tasks)/run/data").deletingLastPathComponent()
            let local = try write(support, "Code/User/\(tasks)/local/data").deletingLastPathComponent()
            expected += [session.path, edits.path, archived.path, chat.path, task.path, local.path]
            try write(cursor, "globalStorage/kilocode.kilo-code/settings.json")
            try write(cursor, "workspaceStorage/id/other/chatSessions/session.json")
            try write(server, "chatEditingSessions")
            try write(insiders, "state.vscdb")
            try write(root, ".copilot/history-session-state-copy/other")
            let workspace = support.appendingPathComponent("Code/User/workspaceStorage/abc")
            try write(workspace, "state.vscdb")
            try write(workspace, "transcripts/private")
            try write(workspace, "other/chatSessions/unrelated")
            try write(workspace, "GitHub.copilot-chat/settings.json")
            try write(support, "Unrelated/User/workspaceStorage/abc/chatSessions/message")
            let alias = workspace.appendingPathComponent("chatEditingSessions")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspace)
            let nested = try write(workspace, "extension/.codex/history.jsonl")
            let copied = try write(root, "copy/Library/Application Support/Code/User/workspaceStorage/id/chatSessions/session")
                .deletingLastPathComponent()
            let remote = root.appendingPathComponent("copy/.vscode-server/data/User/workspaceStorage/id")
            let transcripts = try write(remote, "GitHub.copilot-chat/transcripts/data").deletingLastPathComponent()
            try write(remote, "GitHub.copilot-chat/settings.json")
            let normal = await service.scan()
            #expect(Set(normal.items.map(\.path)) == Set(expected))
            #expect(normal.items.totalBytes == Int64(expected.count * 4096))
            #expect(normal.coverage.contains { $0.path == alias.path && $0.state == .excluded })
            #expect(normal.items.allSatisfy { $0.protection != nil })
            #expect(normal.items.first { $0.kind == .logs }?.tool == "GitHub Copilot")
            #expect(normal.items.first { $0.path == archived.path }?.tool == "GitHub Copilot")
            #expect(normal.items.first { $0.path == chat.path }?.tool == "Cursor")
            #expect(Set(normal.items.filter { $0.tool == "Kilo Code" }.map(\.path)) == [task.path, local.path])
            for folder in [session, edits] {
                #expect(normal.items.first { $0.path == folder.path }?.tool == "VS Code")
            }
            let roots = [copied.path, workspace.path, remote.path, transcripts.path, server.path]
            let added = await service.scan(additionalRoots: roots)
            let deep = await service.scan(deep: true)
            let both = await service.scan(deep: true, additionalRoots: roots)
            for report in [added, deep, both] {
                #expect(Set(report.items.map(\.path)) == Set(expected + [nested.path, copied.path, transcripts.path]))
                #expect(report.items.count == expected.count + 3 && report.warnings.isEmpty)
                #expect(report.items.first { $0.path == transcripts.path }?.tool == "GitHub Copilot")
                for item in report.items where item.path != nested.path {
                    #expect(item.protection != nil)
                    await #expect(throws: (any Error).self) { try await service.remove(item) }
                }
            }
        }
    }

    @Test("Claude session tool output is grouped once, separate from transcripts and personal memory")
    func claudeToolResults() async throws {
        try await withFixture { root, _ in
            let id = UUID().uuidString
            let home = root.appendingPathComponent(".claude/projects/team")
            let custom = root.appendingPathComponent("alternate")
            let transcript = try write(home, id + ".jsonl")
            let results = try write(home, "\(id)/tool-results/output.txt").deletingLastPathComponent()
            try write(results, "structured.jsonl")
            let alternate = try write(custom, "projects/other/\(id)/tool-results/debug.txt").deletingLastPathComponent()
            try write(home, "memory/tool-results/private.md")
            try write(home, "not-a-session/tool-results/unrelated.txt")
            try write(home, "\(id)/other.txt")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["CLAUDE_CONFIG_DIR": custom.path]) { _ in
                Issue.record("Saved tool results are read-only.")
            }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(Set(report.items.map(\.path)) == [transcript.path, results.path, alternate.path])
                #expect(report.items.count == 3 && report.items.totalBytes == 4 * 4096)
                #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [transcript.path])
                for item in report.items where item.path != transcript.path {
                    #expect(item.tool == "Claude Code" && item.protection != nil)
                    #expect(item.project == (item.path == results.path ? "team" : "other"))
                    await #expect(throws: (any Error).self) { try await service.remove(item) }
                }
            }
        }
    }

    @Test("A known database includes its allocated SQLite sidecars as read-only data")
    func databaseCoverage() async throws {
        try await withFixture { root, service in
            let folder = root.appendingPathComponent(".codex")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.appendingPathComponent("state_5.sqlite").path
            var db: OpaquePointer?
            try #require(sqlite3_open(path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = "PRAGMA journal_mode=WAL; CREATE TABLE example (data BLOB); INSERT INTO example VALUES (zeroblob(65536));"
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            try write(root, ".codex/unrelated.sqlite-wal")
            let report = await service.scan(deep: true)
            #expect(Set(report.items.map(\.path)) == [path, path + "-wal", path + "-shm"])
            #expect(report.items.totalBytes >= 65536)
            #expect(report.items.allSatisfy { $0.protection != nil })
        }
    }

    @Test("OpenClaw counts each agent's sessions and named database stores without walking configuration")
    func openClaw() async throws {
        try await withFixture { root, service in
            let agents = root.appendingPathComponent(".openclaw/agents")
            let main = agents.appendingPathComponent("main")
            let sessions = try write(main, "sessions/first.jsonl").deletingLastPathComponent()
            try write(sessions, "other/session.jsonl")
            let db = "agent/openclaw-agent.sqlite"
            let files = try ["", "-wal", "-shm", "-journal"].map { try write(main, db + $0).path }
            let second = try write(agents, "other/sessions/second.jsonl").deletingLastPathComponent()
            let copy = root.appendingPathComponent("copy/.openclaw/agents/mirror")
            let copied = try write(copy, db)
            for path in ["sessions.jsonl", "agent/auth.json", "agent/openclaw-agent.sqlite.old",
                         "agent/unrelated.sqlite", "configuration/private.gguf", ".codex/history.jsonl"] {
                try write(main, path)
            }
            try write(copy, "config/rollout-extra.jsonl")
            try write(root, "ordinary/" + db)
            try write(root, "misnamed/agents/test/" + db)
            try write(agents, "wrong/sessions")
            try write(agents, "wrong/" + db + "/not-a-file")
            try FileManager.default.createSymbolicLink(at: agents.appendingPathComponent("alias"), withDestinationURL: main)
            let link = agents.appendingPathComponent("linked")
            try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link.appendingPathComponent("agent"),
                                                       withDestinationURL: main.appendingPathComponent("agent"))
            let quick = await service.scan()
            let expected = files + [sessions.path, second.path]
            #expect(quick.warnings.isEmpty && quick.items.count == expected.count)
            #expect(Set(quick.items.map(\.path)) == Set(expected))
            #expect(quick.items.totalBytes == 7 * 4096)
            let roots = [agents.path, main.path, copy.path, copied.deletingLastPathComponent().path]
            let deep = await service.scan(deep: true, additionalRoots: roots)
            let added = await service.scan(additionalRoots: roots)
            let selected = await service.scanFolders(roots)
            for report in [deep, added, selected] {
                #expect(report.items.count == 7 && report.items.totalBytes == 8 * 4096)
                #expect(Set(report.items.map(\.path)) == Set(expected + [copied.path]))
                #expect(report.items.allSatisfy { $0.tool == "OpenClaw" && $0.kind == .sessions && $0.protection != nil })
                #expect(report.items.first { $0.path == copied.path }?.discovery?.contains("mirror") == true)
            }
            let agent = await service.scanFolders([main.path])
            #expect(Set(agent.items.map(\.path)) == Set(files + [sessions.path]))
            let dbOnly = await service.scanFolders([main.path + "/agent"])
            #expect(Set(dbOnly.items.map(\.path)) == Set(files))
            let sessionsOnly = await service.scanFolders([sessions.path])
            #expect(sessionsOnly.items.map(\.path) == [sessions.path])
            #expect(selected.items.allSatisfy { $0.fingerprint.isEmpty })
        }
    }

    @Test("Ollama tags count actual allocated blobs once and expose partial downloads and missing layers")
    func ollamaModels() async throws {
        try await withFixture { root, service in
            let models = root.appendingPathComponent(".ollama/models")
            let shared = String(repeating: "a", count: 64)
            let missing = String(repeating: "b", count: 64)
            try write(models, "blobs/sha256-\(shared)")
            try write(models, "blobs/sha256-\(missing)-partial-0")
            try write(models, "blobs/sha256-\(missing)-partial-notes")
            try write(models, "blobs/name-partial-1")
            for tag in ["latest", "small"] {
                let config = String(repeating: tag == "latest" ? "c" : "d", count: 64)
                try write(models, "blobs/sha256-\(config)")
                let manifest = try write(models, "manifests/registry/library/example/\(tag)")
                let json = """
                    {"config":{"digest":"sha256:\(config)","size":4096},"layers":[
                        {"digest":"sha256:\(shared)"},{"digest":"sha256:\(shared)"},{"digest":"sha256:\(missing)"}
                    ]}
                    """
                try Data(json.utf8).write(to: manifest)
            }
            let report = await service.scan()
            let stores = await AIModelService.inspect(report.items)
            let store = try #require(stores.first)
            #expect(store.warning == nil)
            #expect(store.sharedBytes == 4096)
            #expect(store.incompleteFiles == 1 && store.incompleteBytes == 4096)
            #expect(store.versions.map(\.name) == ["registry/library/example:latest", "registry/library/example:small"])
            for version in store.versions {
                #expect(version.bytes == 8192 && version.sharedBytes == 4096)
                #expect(version.missingFiles == 1)
                #expect(version.exclusiveBytes == nil)
            }
        }
    }

    @Test("Model savings exclude shared blobs, hard links and partial files")
    func modelSavings() async throws {
        try await withFixture { root, service in
            let models = root.appendingPathComponent(".ollama/models")
            let shared = String(repeating: "a", count: 64)
            try write(models, "blobs/sha256-\(shared)")
            try write(models, "blobs/sha256-\(shared)-partial")
            for tag in ["large", "small"] {
                let config = String(repeating: tag == "large" ? "b" : "c", count: 64)
                let file = try write(models, "blobs/sha256-\(config)")
                if tag == "large" {
                    try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("outside"))
                }
                let manifest = try write(models, "manifests/registry/library/example/\(tag)")
                let json = """
                    {"config":{"digest":"sha256:\(config)"},"layers":[{"digest":"sha256:\(shared)"}]}
                    """
                try Data(json.utf8).write(to: manifest)
            }
            let report = await service.scan()
            let stores = await AIModelService.inspect(report.items)
            let store = try #require(stores.first)
            #expect(store.sharedBytes == 4096 && store.incompleteBytes == 4096)
            #expect(store.versions.map(\.exclusiveBytes) == [0, 4096])
        }
    }

    @Test("Malformed, linked, oversized and replaced Ollama metadata cannot redirect model inspection")
    func invalidModels() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let models = root.appendingPathComponent(".ollama/models")
            let tags = models.appendingPathComponent("manifests/registry/library/example")
            let malformed = try write(tags, "invalid")
            let large = try write(tags, "large")
            try Data(count: 512 * 1024 + 1).write(to: large)
            let elsewhere = try write(root, "outside/manifest")
            try Data(#"{"config":{"digest":"../../outside"},"layers":[]}"#.utf8).write(to: elsewhere)
            try fm.createSymbolicLink(at: tags.appendingPathComponent("alias"), withDestinationURL: elsewhere)
            try fm.linkItem(at: elsewhere, to: tags.appendingPathComponent("hardlink"))
            let report = await service.scan()
            let initial = await AIModelService.inspect(report.items)
            let store = try #require(initial.first)
            #expect(store.warning != nil && store.versions.isEmpty && store.sharedBytes == 0)
            try Data("{}".utf8).write(to: malformed)
            let changed = await AIModelService.inspect(report.items)
            #expect(changed.first?.warning?.contains("rescan") == true)
            let moved = root.appendingPathComponent("replaced")
            try fm.moveItem(at: models, to: moved)
            try fm.createSymbolicLink(at: models, withDestinationURL: moved)
            let redirected = await AIModelService.inspect(report.items)
            #expect(redirected.first?.warning?.contains("rescan") == true)
            #expect(fm.fileExists(atPath: elsewhere.path))
        }
    }

    @Test("Hugging Face snapshots share only literal links to blobs in the same model store")
    func huggingFaceModels() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let model = root.appendingPathComponent(".cache/huggingface/hub/models--team--demo")
            try write(model, "blobs/one")
            try write(model, "blobs/two.incomplete")
            for revision in ["alpha", "beta"] {
                let snapshot = model.appendingPathComponent("snapshots/\(revision)/weights")
                try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: snapshot.appendingPathComponent("model.bin").path,
                                          withDestinationPath: "../../../blobs/one")
                try fm.createSymbolicLink(atPath: snapshot.appendingPathComponent("external.bin").path,
                                          withDestinationPath: "../../../../elsewhere/blobs/one")
            }
            let report = await service.scan()
            let stores = await AIModelService.inspect(report.items)
            let store = try #require(stores.first)
            #expect(store.name == "team/demo")
            #expect(store.sharedBytes == 4096 && store.incompleteBytes == 4096)
            #expect(store.versions.map(\.name) == ["alpha", "beta"])
            for version in store.versions {
                #expect(version.bytes == 4096 && version.sharedBytes == 4096 && version.missingFiles == 1)
            }
        }
    }

    @Test("Hugging Face shared weights are allocated once and never included in version savings")
    func sharedHubModels() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let hub = root.appendingPathComponent(".cache/huggingface/hub")
            let digest = String(repeating: "a", count: 64)
            let blob = try write(hub, "blobs/aa/\(digest)")
            try write(hub, ".locks/models--team--one/lease.lock")
            for folder in ["blobs/aa", "blobs", ".locks/models--team--one", ".locks"] {
                try age(hub.appendingPathComponent(folder))
            }
            for repo in ["one", "two"] {
                let model = hub.appendingPathComponent("models--team--\(repo)")
                try fm.createDirectory(at: model.appendingPathComponent("blobs"), withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: model.path + "/blobs/etag",
                                          withDestinationPath: "../../blobs/aa/\(digest)")
                try write(model, "snapshots/alpha/local.bin")
                for revision in ["alpha", "beta"] {
                    let snapshot = model.appendingPathComponent("snapshots/\(revision)")
                    try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
                    try fm.createSymbolicLink(atPath: snapshot.path + "/weights.bin", withDestinationPath: "../../blobs/etag")
                }
            }
            let report = await service.scan()
            #expect(report.items.count == 4 && report.items.totalBytes == 4 * 4096)
            let stores = await AIModelService.inspect(Array(report.items.reversed()))
            #expect(stores.map(\.item).totalBytes == report.items.totalBytes)
            for name in ["Shared blobs", "Hub locks"] {
                let store = try #require(stores.first { $0.name == name })
                #expect(store.item.protection != nil && store.versions.isEmpty && store.warning == nil)
                await #expect(throws: (any Error).self) { try await service.remove(store.item) }
            }
            for name in ["team/one", "team/two"] {
                let store = try #require(stores.first { $0.name == name })
                #expect(store.item.bytes == 4096 && store.sharedBytes == 0 && store.externalSharedBytes == 4096)
                #expect(store.versions.map(\.bytes) == [8192, 4096])
                #expect(store.versions.map(\.sharedBytes) == [4096, 4096])
                #expect(store.versions.map(\.exclusiveBytes) == [4096, 0])
                #expect(store.versions.allSatisfy { $0.missingFiles == 0 })
            }
            let omitted = await AIModelService.inspect(report.items.filter { !$0.path.hasSuffix("/blobs") })
            try Data(repeating: 1, count: 4096).write(to: blob, options: .atomic)
            let changed = await AIModelService.inspect(report.items)
            #expect(changed.first { $0.name == "Shared blobs" }?.warning?.contains("rescan") == true)
            for store in (omitted + changed) where store.name.hasPrefix("team/") {
                #expect(store.externalSharedBytes == 0)
                #expect(store.versions.map(\.missingFiles) == [1, 1])
                #expect(store.versions.allSatisfy { $0.exclusiveBytes == nil })
            }
        }
    }

    @Test("Shared model references cannot borrow from another hub or use malformed or linked targets")
    func invalidSharedHubModels() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let hub = root.appendingPathComponent(".cache/huggingface/hub")
            let model = hub.appendingPathComponent("models--team--demo")
            let digest = String(repeating: "a", count: 64)
            let outside = try write(root, "other/.cache/huggingface/hub/blobs/aa/\(digest)")
            try write(hub, "blobs/bb/\(digest)")
            try write(hub, "blobs/aa/aa")
            try fm.createSymbolicLink(at: hub.appendingPathComponent("blobs/aa/\(digest)"), withDestinationURL: outside)
            try fm.createDirectory(at: model.appendingPathComponent("blobs"), withIntermediateDirectories: true)
            try fm.createDirectory(at: model.appendingPathComponent("snapshots/alpha"), withIntermediateDirectories: true)
            let targets = ["../../blobs/bb/\(digest)", "../../blobs/aa/aa", "../../blobs/aa/\(digest)", outside.path]
            for (index, target) in targets.enumerated() {
                try fm.createSymbolicLink(atPath: model.path + "/blobs/\(index)", withDestinationPath: target)
                try fm.createSymbolicLink(atPath: model.path + "/snapshots/alpha/\(index)",
                                          withDestinationPath: "../../blobs/\(index)")
            }
            let report = await service.scan(deep: true)
            let stores = await AIModelService.inspect(report.items)
            #expect(stores.filter { $0.name == "Shared blobs" }.count == 2)
            let store = try #require(stores.first { $0.name == "team/demo" })
            #expect(store.externalSharedBytes == 0 && store.versions.first?.bytes == 0)
            #expect(store.versions.first?.missingFiles == targets.count)
            #expect(store.versions.first?.exclusiveBytes == nil)
        }
    }

    @Test("LM Studio files and PyTorch checkpoints use only names and file metadata")
    func localCheckpoints() async throws {
        try await withFixture { root, service in
            try write(root, ".lmstudio/models/acme/demo/small.gguf")
            try write(root, ".lmstudio/models/acme/demo/model-partial-eval.gguf")
            try write(root, ".lmstudio/models/acme/demo/large.gguf.partial")
            try write(root, ".cache/torch/hub/checkpoints/model.pt")
            try write(root, ".cache/torch/hub/checkpoints/other.pth.part")
            try write(root, ".codex/tmp/irrelevant.bin")
            let report = await service.scan()
            let stores = await AIModelService.inspect(report.items)
            #expect(stores.count == 3)
            #expect(stores.allSatisfy { $0.warning == nil })
            let lm = try #require(stores.first { $0.item.tool == "LM Studio" })
            #expect(lm.versions.map(\.name) == ["demo/model-partial-eval.gguf", "demo/small.gguf"])
            #expect(lm.incompleteFiles == 1 && lm.incompleteBytes == 4096)
            let limited = await AIModelService.inspect([lm.item], entryLimit: 2)
            #expect(limited.first?.warning?.contains("2 entries") == true)
            #expect(limited.first?.versions.isEmpty == true && limited.first?.item.bytes == lm.item.bytes)
            let checkpoint = try #require(stores.first { $0.name == "model.pt" })
            #expect(checkpoint.versions.map(\.name) == ["model.pt"])
            #expect(checkpoint.versions.first?.exclusiveBytes == 4096)
            #expect(stores.contains { $0.name == "other.pth.part" && $0.incompleteBytes == 4096 })
            let docker = AIItem(target: AITarget(id: "docker", name: "container", image: nil),
                tool: lm.item.tool, kind: .models, path: lm.item.path, bytes: lm.item.bytes,
                modified: lm.item.modified, fingerprint: lm.item.fingerprint, protection: nil)
            let remote = await AIModelService.inspect([docker])
            #expect(remote.first?.versions.isEmpty == true && remote.first?.warning != nil)
        }
    }

    @Test("Nested read-only stores protect scratch and transcript items on scan and recheck")
    func nestedReadOnlyStores() async throws {
        try await withFixture { root, _ in
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path]) { _ in
                Issue.record("A read-only store must not reach Trash.")
            }
            let scratch = root.appendingPathComponent(".codex/tmp")
            let stores = [
                "database/.codex/state_5.sqlite", "companion/opencode.db-wal",
                "backup/.codex/db-backups/recovery", "desktop/Library/Application Support/com.openai.chat/data",
                "editor/Library/Application Support/Code/User/workspaceStorage/abc/chatSessions/session.jsonl",
                "server/.vscode-server-insiders/data/User/workspaceStorage/id/chatEditingSessions/session.jsonl",
                "archived/.copilot/history-session-state/old/events.jsonl",
                "outputs/.claude/projects/team/\(UUID().uuidString)/tool-results/answer.txt",
                "copilot/.github/copilot-instructions.md", "claude/.claude/rules/project.md",
                "shared/.cache/huggingface/hub/blobs/ab/weights", "locks/.cache/huggingface/hub/.locks/models--demo/lease",
                "model/.cache/modelscope/hub/models/team/checkpoint/weight.bin",
                "assets/.cache/huggingface/assets/test/archive", "local/Library/Caches/llama.cpp/download",
                "agent/.openclaw/agents/main/agent/openclaw-agent.sqlite",
                "copied/.config/Code/User/globalStorage/kilocode.kilo-code/tasks/session",
                "recovery/.gemini/tmp/project/checkpoint", "brain/.gemini/antigravity/brain/job/data"
            ]
            var protected = Set<String>()
            for store in stores {
                var folder = try write(scratch, store).deletingLastPathComponent()
                while folder.path != scratch.path {
                    try age(folder)
                    if folder.deletingLastPathComponent().path == scratch.path { protected.insert(folder.path) }
                    folder = folder.deletingLastPathComponent()
                }
            }
            let backup = try write(root, ".codex/sessions/project/.codex/db-backups/recovery.jsonl")
            protected.insert(backup.path)
            let ordinary = try write(scratch, "state_5.sqlite-wal.old")
            let session = try write(root, ".codex/sessions/project/db-backups/session.jsonl")
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.items.count == protected.count + 2)
                #expect(Set(report.items.filter { $0.protection != nil }.map(\.path)) == protected)
                #expect(Set(report.items.filter { $0.blockedReason == nil }.map(\.path)) == [ordinary.path, session.path])
                for item in report.items where protected.contains(item.path) {
                    // Recheck independently of the protection flag supplied by the caller.
                    let reviewed = AIItem(target: item.target, tool: item.tool, kind: item.kind, path: item.path,
                                          bytes: item.bytes, modified: item.modified, fingerprint: item.fingerprint,
                                          protection: nil)
                    #expect(reviewed.blockedReason == nil)
                    await #expect(throws: (any Error).self) { try await service.remove(reviewed) }
                }
            }
        }
    }

    @Test("Sibling transcript checks match individual files across ordinary and protected parents")
    func transcriptParents() async throws {
        try await withFixture { root, service in
            let sessions = root.appendingPathComponent(".codex/sessions")
            let folders = ["team", "team/.codex/db-backups", "team/.codex/db-backups/nested",
                           "team/.codex/db-backups-copy", "team/.claude/projects/test/tool-results"]
            for folder in folders {
                for name in ["first.jsonl", "final-π.jsonl"] { try write(sessions, "\(folder)/\(name)") }
            }
            let report = await service.scan()
            #expect(report.items.count == 10 && report.warnings.isEmpty)
            #expect(report.items.filter { $0.protection != nil }.count == 6)
            let rule = AIRule("Codex", .sessions, ".codex/sessions", .files)
            for item in report.items {
                let file = try MacAIService.Entry.read(item.path)
                let individual = try file.item(rule: rule, revalidating: true, excluding: []) {
                    Issue.record("A synthetic transcript could not be checked.")
                }
                #expect(item.protection == individual.protection && item.fingerprint == individual.fingerprint)
            }
        }
    }

    @Test("Deep Scan finds relocated rules once, including owned, review-only and Git entries")
    func deepRules() async throws {
        try await withFixture { root, service in
            let standard = try write(root, ".codex/sessions/rollout-2026-11-12.jsonl")
            let history = try write(root, ".aider.chat.history.md")
            let relocated = try write(root, "other/home/.codex/history.jsonl")
            let backup = try write(root, "other/home/.codex/db-backups/backup.sqlite")
            let git = try write(root, "project/nested/.claude/projects/one/session.jsonl")
            try write(root, "project/.GiT/HEAD")
            try write(root, "other/home/.codex/auth.json")
            try write(root, "other/home/NOTES.md")
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"),
                                                       withDestinationURL: root.appendingPathComponent("other"))
            let normal = await service.scan()
            #expect(Set(normal.items.map(\.path)) == [standard.path, history.path])
            let report = await service.scan(deep: true)
            #expect(report.warnings.isEmpty)
            #expect(report.items.count == 5)
            #expect(Set(report.items.map(\.path)) == [standard.path, history.path, relocated.path, backup.path, git.path])
            for path in [git.path, backup.path] {
                let item = try #require(report.items.first { $0.path == path })
                #expect(item.protection != nil)
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
            let selected = try #require(report.items.first { $0.path == relocated.path })
            #expect(selected.blockedReason == nil)
            try await service.remove(selected)
            #expect(!FileManager.default.fileExists(atPath: relocated.path))
            #expect(FileManager.default.fileExists(atPath: standard.path))
        }
    }

    @Test("Deep removal rechecks all ancestors for newly created repositories")
    func deepAncestorChange() async throws {
        try await withFixture { root, service in
            let file = try write(root, "other/home/.codex/sessions/2026/session.jsonl")
            let report = await service.scan(deep: true)
            let selected = try #require(report.items.first { $0.path == file.path })
            #expect(selected.blockedReason == nil)
            try write(root, "other/.git")
            await #expect(throws: (any Error).self) { try await service.remove(selected) }
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("Heuristic scratch and rollout matches remain protected and do not overlap")
    func possibleArtifacts() async throws {
        try await withFixture { root, service in
            let scratch = try write(root, "renamed/session/scratch/rollout-2025-01-01.jsonl")
            try write(root, "renamed/session/worktrees/repo/file")
            let agent = try write(root, "agent-job/run/scratch/file")
            let claude = try write(root, "claude-501/data")
            let rollout = try write(root, "archives/rollout-2025-03-17.jsonl")
            try write(root, "unrelated/scratch/data")
            try write(root, "archives/general.jsonl")
            let normal = await service.scan()
            #expect(normal.items.isEmpty)
            let report = await service.scan(deep: true)
            #expect(Set(report.items.map(\.path)) == [
                scratch.deletingLastPathComponent().path, agent.deletingLastPathComponent().path,
                claude.deletingLastPathComponent().path, rollout.path
            ])
            for item in report.items {
                #expect(item.protection != nil)
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
        }
    }

    @Test("A relocated cache root adds only known read-only caches in both scan modes")
    func relocatedCaches() async throws {
        try await withFixture { root, _ in
            let standard = try write(root, ".cache/whisper/default")
            let custom = root.appendingPathComponent("shared caches")
            let relocated = try ["opencode/data", "whisper/model", "huggingface/hub/model", "torch/hub/checkpoints/one"]
                .map { try write(custom, $0).path }
            try write(custom, "torch/hub/unrelated")
            try write(custom, "other/cache")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["XDG_CACHE_HOME": custom.path]) { _ in
                Issue.record("A relocated cache must not reach Trash.")
            }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.warnings.isEmpty)
                #expect(report.items.count == 5)
                #expect(report.items.totalBytes == 5 * 4096)
                #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [standard.path])
                #expect(Set(report.items.filter { $0.protection != nil }.map(\.path)) == Set(relocated))
                for item in report.items where item.path != standard.path {
                    await #expect(throws: (any Error).self) { try await service.remove(item) }
                }
            }
        }
    }

    @Test("Configured model and data homes report only the named stores, without duplicates")
    func moreConfiguredHomes() async throws {
        try await withFixture { root, _ in
            let models = root.appendingPathComponent("models")
            let hub = try write(models, "hf/hub/models--team--demo/config.json").deletingLastPathComponent()
            let datasets = try write(models, "hf/datasets/data.arrow").deletingLastPathComponent()
            let xet = try write(models, "hf/xet/part.gguf").deletingLastPathComponent()
            let checkpoint = try write(models, "pt/hub/checkpoints/demo.pt")
            let database = try write(root, "data/opencode/opencode.db")
            let journal = try write(root, "data/opencode/opencode.db-wal")
            let log = try write(root, "data/opencode/log/run.log")
            try write(models, "hf/token")
            try write(models, "pt/hub/unrelated.txt")
            try write(root, "data/opencode/auth.json")
            try write(root, "data/unrelated/cache")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["HF_HOME": models.path + "/hf", "TORCH_HOME": models.path + "/pt",
                                                     "XDG_DATA_HOME": root.path + "/data"]) { _ in
                Issue.record("Configured stores must stay read-only.")
            }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.warnings.isEmpty)
                let expected = [hub, checkpoint, database, journal, log, datasets, xet].map(\.path)
                #expect(Set(report.items.map(\.path)) == Set(expected))
                #expect(report.items.count == 7 && report.items.totalBytes == 7 * 4096)
                let caches = report.items.filter { $0.tool == "Hugging Face" && $0.kind == .caches }
                #expect(Set(caches.map(\.path)) == [datasets.path, xet.path])
                #expect(report.items.allSatisfy { $0.protection != nil })
            }
        }
    }

    @Test("Overlapping model homes count each checkpoint once and keep surrounding scratch protected")
    func overlappingModelHomes() async throws {
        try await withFixture { root, _ in
            let models = root.appendingPathComponent("relocated")
            try write(models, "hub/checkpoints/model.pt")
            let scratch = root.appendingPathComponent(".codex/tmp/job")
            try write(scratch, "hf/hub/model")
            try age(scratch.appendingPathComponent("hf/hub"))
            try age(scratch.appendingPathComponent("hf"))
            try age(scratch)
            for hf in [models, scratch.appendingPathComponent("hf")] {
                let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                           environment: ["HF_HOME": hf.path, "TORCH_HOME": models.path]) { _ in
                    Issue.record("Configured model homes must stay read-only.")
                }
                let report = await service.scan(deep: true)
                #expect(report.items.count == 2 && report.items.totalBytes == 8192)
                if hf != models {
                    let protected = try #require(report.items.first { $0.path == scratch.path })
                    #expect(protected.protection != nil)
                    await #expect(throws: (any Error).self) { try await service.remove(protected) }
                }
            }
        }
    }

    @Test("Direct model overrides measure only dedicated stores without reading arbitrary manifests")
    func directModelCaches() async throws {
        try await withFixture { root, _ in
            let ollama = root.appendingPathComponent("models/llm")
            let hub = root.appendingPathComponent("models/remote")
            let blob = String(repeating: "a", count: 64)
            try write(ollama, "blobs/sha256-\(blob)")
            try write(ollama, "blobs/sha256-\(blob)-partial-0")
            try write(ollama, "manifests/registry/team/example/tag.part")
            try write(ollama, "private.txt")
            try write(ollama, "documents/other.bin")
            try write(hub, "models--team--demo/snapshots/abc/model.bin")
            try write(hub, "datasets--team--data/refs/main")
            try write(hub, "blobs/ab/weights")
            try write(hub, ".locks/models--team--demo/lease.lock")
            try write(hub, "token")
            try write(hub, "models--/unrelated")
            try write(hub, "models--file")
            try write(hub, "other/private")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["HF_HUB_CACHE": hub.path, "OLLAMA_MODELS": ollama.path + "/"]) { _ in
                Issue.record("A configured model store must stay read-only.")
            }
            for deep in [false, true] {
                let report = await service.scan(deep: deep, additionalRoots: [ollama.path, hub.path + "/blobs"])
                #expect(report.warnings.isEmpty && report.items.count == 6)
                #expect(report.items.totalBytes == 7 * 4096)
                #expect(report.items.allSatisfy { $0.kind == .models && $0.protection != nil })
                for item in report.items {
                    await #expect(throws: (any Error).self) { try await service.remove(item) }
                }
                let stores = await AIModelService.inspect(report.items)
                let blobs = try #require(stores.first { $0.name == "Ollama blobs" })
                #expect(blobs.incompleteFiles == 1 && blobs.incompleteBytes == 4096)
                let tags = try #require(stores.first { $0.name == "Ollama manifests" })
                #expect(tags.incompleteFiles == 0 && tags.warning != nil && tags.versions.isEmpty)
                let model = try #require(stores.first { $0.name == "team/demo" })
                #expect(model.versions.map(\.name) == ["abc"] && model.versions.first?.bytes == 4096)
            }
        }
    }

    @Test("Deep and added folders discover standalone model filenames without reading files or duplicating stores")
    func standaloneModels() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let folder = root.appendingPathComponent("Downloads")
            let first = try write(folder, "demo.GGUF")
            let second = try write(folder, "nested/weights.SafeTensors")
            let linked = folder.appendingPathComponent("nested/another.gguf")
            try fm.linkItem(at: first, to: linked)
            try fm.createSymbolicLink(at: folder.appendingPathComponent("alias.gguf"), withDestinationURL: first)
            let nested = second.deletingLastPathComponent()
            try fm.createSymbolicLink(at: folder.appendingPathComponent("alias"), withDestinationURL: nested)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: second.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: second.path) }
            for path in [".gguf", ".safetensors", "model.gguf.partial", "model.safetensors.json", "model.bin",
                         "folder.gguf/readme", "repo/.git/internal.gguf", ".Trash/discarded.safetensors"] {
                try write(folder, path)
            }
            let catalog = try write(root, ".lmstudio/models/team/known.gguf").deletingLastPathComponent()
            let quick = await service.scan()
            #expect(quick.items.map(\.path) == [catalog.path])
            let added = [nested.path, folder.path, catalog.path]
            for (deep, roots) in [(false, added), (true, []), (true, added)] {
                let report = await service.scan(deep: deep, additionalRoots: roots)
                #expect(report.warnings.isEmpty)
                #expect(report.items.count == 4 && report.items.totalBytes == 3 * 4096)
                #expect(report.items.first { $0.path == catalog.path }?.tool == "LM Studio")
                let standalone = report.items.filter { $0.tool == "Standalone models" }
                #expect(Set(standalone.map(\.path)) == [first.path, second.path, linked.path])
                #expect(standalone.totalBytes == 2 * 4096)
                #expect(standalone.allSatisfy {
                    $0.kind == .models && $0.protection != nil && $0.fingerprint.isEmpty &&
                        $0.discovery?.contains("filename extension only") == true
                })
                let item = try #require(standalone.first { $0.path == second.path })
                await #expect(throws: (any Error).self) { try await service.remove(item) }
                // Even a stale selection without the review-only label must fail revalidation.
                let stale = AIItem(target: item.target, tool: item.tool, kind: item.kind, path: item.path,
                                   bytes: item.bytes, modified: item.modified, fingerprint: item.fingerprint,
                                   protection: nil, project: item.project, discovery: item.discovery)
                try #require(stale.blockedReason == nil)
                await #expect(throws: (any Error).self) { try await service.remove(stale) }
                #expect(fm.fileExists(atPath: second.path))
            }
        }
    }

    @Test("Transcript trees expose standalone weights only in Deep or explicitly added folders")
    func transcriptModels() async throws {
        try await withFixture { root, service in
            let run = root.appendingPathComponent(".codex/sessions/run")
            let transcript = try write(run, "session.jsonl")
            let weights = try write(run, "checkpoints/model.SafeTensors")
            let checkpoints = weights.deletingLastPathComponent()
            let sibling = try write(run, "other/model.gguf")
            let claude = try write(root, ".claude/projects/team/demo.GGUF")
            let copied = try write(root, "drive/.codex/archived_sessions/old/model.safetensors")
            try write(checkpoints, "incomplete.gguf.partial")
            try FileManager.default.createSymbolicLink(at: checkpoints.appendingPathComponent("alias.gguf"),
                                                       withDestinationURL: sibling)
            try FileManager.default.createSymbolicLink(at: checkpoints.appendingPathComponent("linked"),
                                                       withDestinationURL: sibling.deletingLastPathComponent())
            let quick = await service.scan()
            #expect(quick.items.map(\.path) == [transcript.path])
            let added = await service.scan(additionalRoots: [checkpoints.path])
            #expect(Set(added.items.map(\.path)) == [transcript.path, weights.path])
            #expect(added.items.first { $0.path == transcript.path }?.blockedReason == nil)
            let both = [checkpoints.path, run.path, copied.deletingLastPathComponent().path]
            let expected = [weights.path, sibling.path, claude.path, copied.path]
            for roots in [[], both] {
                let report = await service.scan(deep: true, additionalRoots: roots)
                let models = report.items.filter { $0.kind == .models }
                #expect(report.warnings.isEmpty && report.items.count == 5 && report.items.totalBytes == 5 * 4096)
                #expect(Set(models.map(\.path)) == Set(expected))
                #expect(models.allSatisfy { $0.tool == "Standalone models" && $0.protection != nil && $0.fingerprint.isEmpty })
            }
            let item = try #require(added.items.first { $0.path == weights.path })
            #expect(item.protection != nil && item.fingerprint.isEmpty)
            await #expect(throws: (any Error).self) { try await service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: weights.path))
        }
    }

    @Test("Standalone weights protect enclosing scratch on scan and recheck without changing model stores")
    func modelsInScratch() async throws {
        try await withFixture { root, service in
            let mixed = try write(root, ".codex/tmp/job/sub/weights.GgUf").deletingLastPathComponent()
            let job = mixed.deletingLastPathComponent()
            let second = try write(root, ".codex/tmp/training/data.SAFEtensors").deletingLastPathComponent()
            let other = try write(root, ".codex/tmp/other/notes.gguf.txt").deletingLastPathComponent()
            let catalog = try write(root, ".lmstudio/models/team/known.gguf").deletingLastPathComponent()
            for folder in [mixed, job, second, other, catalog] { try age(folder) }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.items.count == 4 && report.items.totalBytes == 4 * 4096)
                for path in [other.path, catalog.path] {
                    let item = try #require(report.items.first { $0.path == path })
                    #expect(item.blockedReason == nil)
                }
                for path in [job.path, second.path] {
                    let item = try #require(report.items.first { $0.path == path })
                    #expect(item.protection != nil)
                    let prior = AIItem(target: .mac, tool: item.tool, kind: item.kind, path: path,
                                       bytes: item.bytes, modified: item.modified, fingerprint: item.fingerprint,
                                       protection: nil, project: item.project, discovery: item.discovery)
                    try #require(prior.blockedReason == nil)
                    await #expect(throws: (any Error).self) { try await service.remove(prior) }
                    #expect(FileManager.default.fileExists(atPath: path))
                }
            }
        }
    }

    @Test("Two direct model overrides can share a directory without counting the blob store twice")
    func sharedDirectModelCache() async throws {
        try await withFixture { root, _ in
            let cache = root.appendingPathComponent("mixed")
            try write(cache, "models--team--demo/model.bin")
            try write(cache, "blobs/weights")
            try write(cache, "manifests/registry/team/example/tag")
            try write(cache, "notes.md")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["HF_HUB_CACHE": MacAIService.physicalPath(cache.path),
                                                     "OLLAMA_MODELS": cache.path + "/"]) { _ in
                Issue.record("The shared model store is read-only.")
            }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.items.count == 3 && report.items.totalBytes == 3 * 4096)
                #expect(report.items.allSatisfy { $0.protection != nil })
                #expect(report.items.first { $0.path.hasSuffix("/models--team--demo") }?.tool == "Hugging Face")
                #expect(report.items.first { $0.path.hasSuffix("/manifests") }?.tool == "Ollama")
                #expect(report.items.filter { $0.path.hasSuffix("/blobs") }.count == 1)
            }
        }
    }

    @Test("An opposite model override narrows each standard store to named read-only children", arguments: [false, true])
    func sharedDefaultModelCache(_ ollamaDefault: Bool) async throws {
        try await withFixture { root, original in
            let cache = root.appendingPathComponent(ollamaDefault ? ".ollama/models" : ".cache/huggingface/hub")
            let stores = ["blobs": "Ollama", "manifests": "Ollama", "models--demo": "Hugging Face", ".locks": "Hugging Face"]
            for name in Array(stores.keys) + ["documents"] {
                try write(cache, "\(name)/data")
                try age(cache.appendingPathComponent(name))
            }
            try write(cache, "models--file")
            try age(cache)
            let before = await original.scan()
            let previous = ollamaDefault ? cache.path : cache.path + "/manifests"
            let stale = try #require(before.items.first { $0.path == previous })
            try #require(stale.blockedReason == nil)
            var overrides = [ollamaDefault ? "HF_HUB_CACHE" : "OLLAMA_MODELS": cache.path]
            for both in [false, true] {
                if both { overrides[ollamaDefault ? "OLLAMA_MODELS" : "HF_HUB_CACHE"] = cache.path + "/" }
                let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                           environment: overrides) { _ in Issue.record("Shared models must stay read-only.") }
                for deep in [false, true] {
                    let report = await service.scan(deep: deep)
                    #expect(report.warnings.isEmpty)
                    #expect(report.items.count == stores.count && report.items.totalBytes == 4 * 4096)
                    #expect(report.items.allSatisfy { $0.kind == .models && $0.protection != nil })
                    for (name, tool) in stores {
                        #expect(report.items.first { $0.path == cache.path + "/" + name }?.tool == tool)
                    }
                }
                await #expect(throws: (any Error).self) { try await service.remove(stale) }
            }
        }
    }

    @Test("Nested direct stores coexist in either order with other tools sharing the outer folder")
    func nestedDirectModelCaches() async throws {
        for ollamaOutside in [false, true] {
            try await withFixture { root, _ in
                let shared = root.appendingPathComponent("shared")
                let nested = shared.appendingPathComponent("nested")
                let ollama = ollamaOutside ? shared : nested
                let hub = ollamaOutside ? nested : shared
                try write(ollama, "blobs/weight")
                try write(hub, "models--team--demo/weights")
                let database = try write(shared, "opencode/opencode.db")
                let notes = try write(shared, "notes.txt")
                try write(nested, "ordinary/private")
                let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                           environment: ["OLLAMA_MODELS": ollama.path, "HF_HUB_CACHE": hub.path,
                                                         "XDG_DATA_HOME": shared.path]) { _ in
                    Issue.record("Mixed stores must be read-only.")
                }
                for deep in [false, true] {
                    let report = await service.scan(deep: deep, additionalRoots: deep ? [nested.path, shared.path] : [])
                    #expect(Set(report.items.map(\.path)) == [
                        ollama.path + "/blobs", hub.path + "/models--team--demo", database.path
                    ])
                    #expect(report.items.count == 3 && report.items.totalBytes == 3 * 4096)
                    #expect(report.items.allSatisfy { $0.protection != nil })
                }
                #expect(FileManager.default.fileExists(atPath: notes.path))
            }
        }
    }

    @Test("A model override beneath another store's measured child adds no duplicate bytes")
    func modelRootInsideBlobs() async throws {
        try await withFixture { root, _ in
            let cache = root.appendingPathComponent("stores")
            let blobs = cache.appendingPathComponent("blobs")
            try write(blobs, "models--demo/model.bin")
            try write(blobs, "manifests/tag")
            for (ollama, hub) in [(cache, blobs), (blobs, cache)] {
                let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                           environment: ["OLLAMA_MODELS": ollama.path, "HF_HUB_CACHE": hub.path]) { _ in
                    Issue.record("Overlapping stores must be read-only.")
                }
                let report = await service.scan(deep: true, additionalRoots: [cache.path, blobs.path])
                #expect(report.items.map(\.path) == [blobs.path])
                #expect(report.items.first?.protection != nil && report.items.totalBytes == 8192)
            }
        }
    }

    @Test("Case variants count aliases once and retain distinct model caches on case-sensitive volumes")
    func caseVariantModelCaches() async throws {
        try await withFixture { root, _ in
            let upper = root.appendingPathComponent("Caches")
            let lower = root.appendingPathComponent("caches")
            try write(upper, "huggingface/hub/models--team--demo/model.bin")
            let distinct = !FileManager.default.fileExists(atPath: lower.path)
            if distinct { try write(lower, "huggingface/hub/models--team--other/model.bin") }
            try write(upper, "blobs/first")
            try write(lower, "blobs/second")
            for (first, second) in [(upper, lower), (lower, upper)] {
                let ordinary = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                            environment: ["XDG_CACHE_HOME": first.path,
                                                          "HF_HOME": second.path + "/huggingface"]) { _ in
                    Issue.record("Relocated caches must be read-only.")
                }
                let direct = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                          environment: ["OLLAMA_MODELS": first.path, "HF_HUB_CACHE": second.path]) { _ in
                    Issue.record("Direct caches must be read-only.")
                }
                for deep in [false, true] {
                    let hubs = await ordinary.scan(deep: deep)
                    #expect(hubs.items.count == (distinct ? 2 : 1))
                    #expect(hubs.items.totalBytes == (distinct ? 8192 : 4096))
                    let blobs = await direct.scan(deep: deep)
                    #expect(blobs.items.count == (distinct ? 2 : 1))
                    #expect(blobs.items.totalBytes == 8192)
                    #expect((hubs.items + blobs.items).allSatisfy { $0.protection != nil })
                }
            }
        }
    }

    @Test("A mixed model location keeps sibling projects visible and protects earlier selections")
    func mixedModelRoot() async throws {
        try await withFixture { root, original in
            let cache = root.appendingPathComponent("shared")
            let model = cache.appendingPathComponent("models--team--demo")
            try write(model, ".codex/history.jsonl")
            let history = try write(cache, "project/.codex/history.jsonl")
            try write(cache, "unrelated/notes.md")
            let before = await original.scan(deep: true)
            let reviewed = try #require(before.items.first { $0.path == history.path })
            #expect(reviewed.blockedReason == nil)
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["HF_HUB_CACHE": cache.path]) { _ in
                Issue.record("A mixed model root must remain read-only.")
            }
            let regular = await service.scan()
            #expect(regular.items.map(\.path) == [model.path])
            let added = await service.scan(additionalRoots: [cache.path, model.path])
            let deep = await service.scan(deep: true)
            let both = await service.scan(deep: true, additionalRoots: [cache.path, model.path])
            for report in [added, deep, both] {
                #expect(Set(report.items.map(\.path)) == [history.path, model.path])
                #expect(report.items.count == 2 && report.items.totalBytes == 8192)
                #expect(report.items.allSatisfy { $0.protection != nil })
            }
            await #expect(throws: (any Error).self) { try await service.remove(reviewed) }
        }
    }

    @Test("Direct model overrides respect existing stores and protect an enclosing scratch item")
    func directModelOverlaps() async throws {
        try await withFixture { root, original in
            let ollama = root.appendingPathComponent(".ollama/models")
            let hub = root.appendingPathComponent(".cache/huggingface/hub")
            let scratch = root.appendingPathComponent(".codex/tmp/job")
            try write(ollama, "blobs/data")
            let model = try write(hub, "models--demo/blob").deletingLastPathComponent()
            try write(scratch, "cache/blobs/data")
            for dir in ["cache/blobs", "cache", ""] { try age(scratch.appendingPathComponent(dir)) }
            let before = await original.scan()
            let reviewed = try #require(before.items.first { $0.path == scratch.path })
            #expect(reviewed.blockedReason == nil)
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["HF_HUB_CACHE": MacAIService.physicalPath(hub.path),
                                                     "OLLAMA_MODELS": scratch.path + "/cache"]) { _ in
                Issue.record("A configured model home must protect the scratch item.")
            }
            let report = await service.scan(deep: true)
            #expect(Set(report.items.map(\.path)) == [ollama.path, model.path, scratch.path])
            #expect(report.items.totalBytes == 3 * 4096)
            #expect(report.items.first { $0.path == scratch.path }?.protection != nil)
            await #expect(throws: (any Error).self) { try await service.remove(reviewed) }
        }
    }

    @Test("A linked, parent or broad model override cannot redirect or include unrelated data")
    func invalidModelOverrides() async throws {
        try await withFixture { root, _ in
            let outside = root.appendingPathComponent("elsewhere")
            let link = root.appendingPathComponent("alias")
            try write(outside, "blobs/data")
            try write(outside, "models--demo/blob")
            try write(root, "models--example/file")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            for path in [link.path, root.path, "/", "relative", root.path + "/other/../elsewhere"] {
                let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                           environment: ["HF_HUB_CACHE": path, "OLLAMA_MODELS": path]) { _ in
                    Issue.record("Invalid model overrides must not reach Trash.")
                }
                let report = await service.scan(deep: true)
                #expect(report.items.isEmpty)
            }
        }
    }

    @Test("A folder-only scan measures selected stores without running the home, temporary or deep scans")
    func selectedFoldersOnly() async throws {
        try await withFixture { root, service in
            let chosen = root.appendingPathComponent(".codex")
            let session = try write(chosen, "sessions/year/record.jsonl")
            let history = try write(chosen, "history.jsonl")
            let log = try write(chosen, "log/latest")
            let scratch = try write(chosen, "tmp/job/notes").deletingLastPathComponent()
            try write(scratch, ".git/ignored.gguf")
            try write(scratch, ".Trash/ignored.jsonl")
            try write(chosen, "sessions/.Trashes/ignored.jsonl")
            try write(chosen, "auth.json")
            try write(root, ".claude/history.jsonl")
            try write(root, "apptec-agent/outside/file")
            let outside = try write(root, "outside/.codex/history.jsonl")
            try FileManager.default.createSymbolicLink(at: chosen.appendingPathComponent("alias"),
                                                       withDestinationURL: outside.deletingLastPathComponent())
            let paths = [chosen.path, chosen.path + "/sessions", chosen.path + "/tmp/job", chosen.path + "/"]
            let report = await service.scanFolders(paths)
            #expect(report.warnings.isEmpty)
            #expect(report.items.count == 4 && report.items.totalBytes == 4 * 4096)
            #expect(Set(report.items.map(\.path)) == [session.path, history.path, log.path, scratch.path])
            #expect(report.coverage.contains { $0.path == chosen.path && $0.state == .checked })
            #expect(report.coverage.allSatisfy { $0.path.hasPrefix(chosen.path) })
            for item in report.items {
                #expect(item.protection != nil && item.fingerprint.isEmpty)
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
            let empty = await service.scanFolders([])
            #expect(empty.items.isEmpty && empty.coverage.isEmpty)
        }
    }

    @Test("Folder-only discovery recognizes configured stores inside the selection and ignores their neighbors")
    func selectedOverrides() async throws {
        try await withFixture { root, _ in
            let drive = root.appendingPathComponent("selected")
            let custom = drive.appendingPathComponent("agent")
            let transcripts = try write(custom, "sessions/team/record.jsonl")
            let history = try write(custom, "history.jsonl")
            let temporary = try write(drive, "T/codex/run/debug").deletingLastPathComponent()
            let cache = try write(drive, "shared/models--team--demo/weights.gguf").deletingLastPathComponent()
            let neighbor = try write(drive, "shared/repo/.codex/history.jsonl")
            let backup = try write(drive, "agent/sessions/nested/projects/team/record.jsonl")
            for path in ["agent/sessions/nested/private.jsonl", "agent/auth.json", "T/other/data", "shared/other/file"] {
                try write(drive, path)
            }
            try write(root, "outside/whisper/model")
            let environment = [
                "CODEX_HOME": custom.path, "CLAUDE_CONFIG_DIR": custom.path + "/sessions/nested",
                "HF_HUB_CACHE": drive.path + "/shared", "XDG_CACHE_HOME": root.path + "/outside"
            ]
            let service = MacAIService(home: root.path, temporaryDirectories: [drive.path + "/T"],
                                       deepRoots: [root.path], environment: environment) { _ in
                Issue.record("Selected locations must be read-only.")
            }
            let report = await service.scanFolders([drive.path, custom.path, drive.path + "/shared"])
            let expected = [transcripts, history, temporary, cache, neighbor, backup]
            #expect(report.items.count == expected.count && report.items.totalBytes == 6 * 4096)
            #expect(Set(report.items.map(\.path)) == Set(expected.map(\.path)))
            #expect(report.items.first { $0.path == cache.path }?.tool == "Hugging Face")
            #expect(report.items.first { $0.path == backup.path }?.tool == "Claude Code")
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
            #expect(report.coverage.allSatisfy { $0.path.hasPrefix(drive.path) })
        }
    }

    @Test("Selecting one project, transcript year or editor task never includes siblings from its parent store")
    func addedStoreSubfolders() async throws {
        try await withFixture { root, service in
            let copy = root.appendingPathComponent("backup")
            let id = UUID().uuidString
            let project = copy.appendingPathComponent(".claude/projects/demo")
            let session = try write(project, "record.jsonl")
            let output = try write(project, "\(id)/tool-results/output.txt").deletingLastPathComponent()
            try write(output, "reply.jsonl")
            let year = try write(copy, ".codex/sessions/2025/chat.jsonl")
            let task = "Library/Application Support/Code/User/globalStorage/kilocode.kilo-code/tasks"
            let run = try write(copy, "\(task)/selected/data").deletingLastPathComponent()
            let cursor = try write(copy, ".cursor/projects/repo/session").deletingLastPathComponent()
            for path in [".claude/projects/other/record.jsonl", ".claude/projects/demo/memory/private.md",
                         ".codex/sessions/2024/other.jsonl", "\(task)/sibling/data", ".cursor/projects/neighbor/old"] {
                try write(copy, path)
            }
            let unrelated = try write(copy, "other/sessions/2025/private.jsonl").deletingLastPathComponent()
            let wrongType = try write(copy, ".codex/history.jsonl/example/private.jsonl").deletingLastPathComponent()
            let paths = [project, year.deletingLastPathComponent(), run, cursor, unrelated, wrongType, output].map(\.path)
            let selected = await service.scanFolders(paths)
            let added = await service.scan(additionalRoots: paths)
            for report in [selected, added] {
                #expect(report.items.count == 5 && report.items.totalBytes == 6 * 4096)
                #expect(Set(report.items.map(\.path)) == [session.path, output.path, year.path, run.path, cursor.path])
                #expect(report.items.allSatisfy { $0.protection != nil })
                #expect(report.items.first { $0.path == output.path }?.project == "demo")
                #expect(report.items.first { $0.path == cursor.path }?.project == "repo")
                #expect(report.items.first { $0.path == run.path }?.tool == "Kilo Code")
            }
            let outputs = await service.scanFolders([output.path])
            #expect(outputs.items.map(\.path) == [output.path])
            #expect(outputs.items.first?.project == "demo" && outputs.items.totalBytes == 8192)
        }
    }

    @Test("A folder-only scan separates configured homes inside aggregates without counting unrelated files")
    func selectedAggregateOverrides() async throws {
        try await withFixture { root, _ in
            let selected = root.appendingPathComponent("selected")
            let job = selected.appendingPathComponent(".codex/cache/job")
            let custom = job.appendingPathComponent("state")
            let session = try write(custom, "history.jsonl")
            try write(custom, "credentials.json")
            try write(custom, "other.jsonl")
            try write(job, "data")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["CODEX_HOME": custom.path]) { _ in
                Issue.record("Nested configured homes must stay protected.")
            }
            for paths in [[selected.path], [job.path], [custom.path, job.path, selected.path]] {
                let report = await service.scanFolders(paths)
                #expect(report.items.count == 2 && report.items.totalBytes == 8192)
                #expect(Set(report.items.map(\.path)) == [job.path, session.path])
                #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
            }
        }
    }

    @Test("Folder-only scans distinguish configured aliases from independent case-sensitive folders")
    func selectedCaseVariants() async throws {
        try await withFixture { root, _ in
            let chosen = root.appendingPathComponent("chosen")
            let upper = chosen.appendingPathComponent("Tool")
            let lower = chosen.appendingPathComponent("tool")
            try write(upper, "history.jsonl")
            try write(upper, "shared/models--demo/weights.bin")
            let distinct = !FileManager.default.fileExists(atPath: lower.path)
            if distinct {
                try write(lower, "history.jsonl")
                try write(lower, "shared/models--demo/weights.bin")
            }
            let service = MacAIService(home: root.path, temporaryDirectories: [],
                                       environment: ["CODEX_HOME": lower.path, "HF_HUB_CACHE": lower.path + "/shared"]) {
                _ in Issue.record("A selected store must be read-only.")
            }
            let actual = distinct ? lower : upper
            let report = await service.scanFolders([chosen.path])
            #expect(report.items.count == 2 && report.items.totalBytes == 8192)
            #expect(Set(report.items.map(\.path)) == [actual.path + "/history.jsonl", actual.path + "/shared/models--demo"])
            #expect(report.items.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        }
    }

    @Test("Folder scans reject links, excluded paths and cancellation before visiting any other location")
    func scopedExclusions() async throws {
        // Test startup-root rejection without ever asking the scanner to open it.
        for raw in ["/", "////", "/.", "/tmp/..", "/.Git", "/.Trashes", "/bad\0path"] {
            #expect(MacAIService.normalizedFolder(raw, allowRoot: false) == nil)
        }
        try await withFixture { root, service in
            try write(root, ".codex/history.jsonl")
            let folder = root.appendingPathComponent("scope")
            try write(folder, ".git/hidden/.codex/history.jsonl")
            try write(folder, ".Trashes/hidden/demo.gguf")
            let alias = folder.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
            let report = await service.scanFolders([folder.path, folder.path + "/.git/hidden", alias.path,
                                                    alias.path + "/.codex", folder.path + "/../.codex",
                                                    folder.path + "/.Trashes", "relative"])
            #expect(report.items.isEmpty)
            #expect(report.coverage.filter { $0.state == .checked }.map(\.path) == [folder.path])
            let cancelled = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await service.scanFolders([root.path])
            }.value
            #expect(cancelled.items.isEmpty && cancelled.coverage.isEmpty)
        }
    }

    @Test("A copied OpenClaw agent inside a transcript folder exposes only the dedicated stores")
    func nestedAgent() async throws {
        try await withFixture { root, service in
            let selected = root.appendingPathComponent(".codex/sessions")
            let agent = selected.appendingPathComponent("archive/.openclaw/agents/demo")
            let sessions = try write(agent, "sessions/conversation.jsonl").deletingLastPathComponent()
            let database = try write(agent, "agent/openclaw-agent.sqlite")
            try write(agent, "sessions/summary.txt")
            try write(agent, "metadata/private.jsonl")
            let quick = await service.scan()
            let deep = await service.scan(deep: true)
            let scoped = await service.scanFolders([selected.path])
            for report in [quick, deep, scoped] {
                #expect(report.items.count == 2 && report.items.totalBytes == 3 * 4096)
                #expect(Set(report.items.map(\.path)) == [sessions.path, database.path])
                #expect(report.items.allSatisfy { $0.protection != nil && $0.tool == "OpenClaw" })
            }
        }
    }

    @Test("Mac discovery recognizes copied Linux editor chat and task locations only under the exact layout")
    func copiedEditorData() async throws {
        try await withFixture { root, service in
            let copy = root.appendingPathComponent("copy/.config")
            let chat = try write(copy, "Cursor/User/workspaceStorage/id/chatSessions/data").deletingLastPathComponent()
            let task = try write(copy, "Code/User/globalStorage/kilocode.kilo-code/tasks/run/data").deletingLastPathComponent()
            let logs = try write(copy, "Windsurf/User/workspaceStorage/id/GitHub.copilot-chat/debug-logs/log")
                .deletingLastPathComponent()
            try write(copy, "Code/User/globalStorage/kilocode.kilo-code/settings.json")
            try write(copy, "Unrelated/User/workspaceStorage/id/chatSessions/data")
            try write(copy, "Cursor/User/workspaceStorage/id/other/chatSessions/data")
            let quick = await service.scan()
            #expect(quick.items.isEmpty)
            let selected = await service.scanFolders([copy.path, chat.path])
            let added = await service.scan(additionalRoots: [copy.path, task.path])
            let deep = await service.scan(deep: true, additionalRoots: [copy.path, logs.path])
            for report in [selected, added, deep] {
                #expect(report.items.count == 3 && report.items.totalBytes == 3 * 4096)
                #expect(Set(report.items.map(\.path)) == [chat.path, task.path, logs.path])
                #expect(Set(report.items.map(\.tool)) == ["Cursor", "GitHub Copilot", "Kilo Code"])
                #expect(report.items.allSatisfy { $0.protection != nil })
            }
        }
    }

    @Test("Added roots work in both modes and do not duplicate nested, known or already measured items")
    func addedRoots() async throws {
        try await withFixture { root, _ in
            let home = root.appendingPathComponent("home")
            let project = root.appendingPathComponent("drive/Example")
            let standard = try write(home, ".codex/cache/data")
            let history = try write(project, ".codex/history.jsonl")
            let scratch = try write(project, ".codex/tmp/job/nested/rollout-1.jsonl")
            let models = try write(root, "models/.ollama/models/blobs/data")
                .deletingLastPathComponent().deletingLastPathComponent()
            let service = MacAIService(home: home.path, temporaryDirectories: [], deepRoots: [root.path]) { _ in
                Issue.record("Added paths must never reach Trash.")
            }
            let roots = [project.path, project.path + "/", scratch.deletingLastPathComponent().path,
                         standard.deletingLastPathComponent().path, models.path, root.path + "/drive"]
            let regular = await service.scan()
            #expect(regular.items.map(\.path) == [standard.path])
            for deep in [false, true] {
                let report = await service.scan(deep: deep, additionalRoots: roots)
                #expect(report.warnings.isEmpty)
                #expect(report.items.count == 4)
                #expect(report.items.totalBytes == 4 * 4096)
                #expect(report.items.contains { $0.path == history.path })
                #expect(report.items.contains { $0.path == models.path })
                #expect(report.coverage.contains { $0.state == .checked })
                #expect(report.coverage.contains { $0.state == .excluded })
                for item in report.items where item.path != standard.path {
                    #expect(item.protection != nil && item.discovery != nil)
                    await #expect(throws: (any Error).self) { try await service.remove(item) }
                }
            }
        }
    }

    @Test("Adding a folder protects exactly the enclosing scratch item even when Deep reaches its parent first")
    func addedFolderInsideScratch() async throws {
        try await withFixture { root, service in
            let scratch = root.appendingPathComponent("drive/project/.codex/tmp")
            let notes = try write(scratch, "job/reports/notes.txt")
            let reports = notes.deletingLastPathComponent()
            let job = reports.deletingLastPathComponent()
            let sibling = try write(scratch, "other/data").deletingLastPathComponent()
            let standard = try write(root, ".codex/tmp/standard/data").deletingLastPathComponent()
            for folder in [reports, job, sibling, standard] { try age(folder) }
            let original = await service.scan(deep: true)
            #expect(original.items.count == 3 && original.items.allSatisfy { $0.blockedReason == nil })
            for added in [job, reports, standard] {
                let report = await service.scan(deep: true, additionalRoots: [added.path])
                #expect(report.items.count == 3 && report.items.totalBytes == 3 * 4096)
                let protected = added == standard ? standard.path : job.path
                #expect(report.items.filter { $0.blockedReason != nil }.map(\.path) == [protected])
                let item = try #require(report.items.first { $0.path == protected })
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
            #expect(FileManager.default.fileExists(atPath: notes.path))
        }
    }

    @Test("An explicitly added project inside a custom home stays read-only without recounting catalog stores")
    func addedProjectInCustomHome() async throws {
        try await withFixture { root, original in
            let shared = root.appendingPathComponent("shared")
            let project = shared.appendingPathComponent("project")
            let history = try write(project, ".codex/history.jsonl")
            let database = try write(shared, "opencode/opencode.db")
            let log = try write(shared, "opencode/log/current")
            let before = await original.scan(deep: true)
            let stale = try #require(before.items.first { $0.path == history.path })
            try #require(stale.blockedReason == nil)
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["XDG_DATA_HOME": shared.path]) { _ in
                Issue.record("An explicitly added project must never reach Trash.")
            }
            let logRoot = log.deletingLastPathComponent().path
            for deep in [false, true] {
                let ordinary = await service.scan(deep: deep)
                #expect(Set(ordinary.items.map(\.path)) == [database.path, log.path])
                for roots in [[project.path], [shared.path], [project.path, shared.path, logRoot]] {
                    let report = await service.scan(deep: deep, additionalRoots: roots)
                    #expect(report.warnings.isEmpty)
                    #expect(Set(report.items.map(\.path)) == [database.path, log.path, history.path])
                    #expect(report.items.count == 3 && report.items.totalBytes == 3 * 4096)
                    #expect(report.items.allSatisfy { $0.protection != nil })
                    #expect(report.coverage.contains { roots.contains($0.path) && $0.state == .checked })
                }
            }
            await #expect(throws: (any Error).self) { try await service.remove(stale) }
        }
    }

    @Test("Adding an override with a catalog-like name does not reinterpret unrelated transcripts")
    func addedCustomHomeLayout() async throws {
        try await withFixture { root, _ in
            let shared = root.appendingPathComponent("relocated/.claude/projects")
            let database = try write(shared, "opencode/opencode.db")
            let history = try write(shared, "project/.codex/history.jsonl")
            try write(shared, "unrelated.jsonl")
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: ["XDG_DATA_HOME": shared.path]) { _ in
                Issue.record("A custom home must stay read-only.")
            }
            for deep in [false, true] {
                let report = await service.scan(deep: deep, additionalRoots: [shared.path])
                #expect(Set(report.items.map(\.path)) == [database.path, history.path])
                #expect(report.items.allSatisfy { $0.protection != nil })
            }
        }
    }

    @Test("Overlapping added roots retain case-distinct project paths and count aliases once")
    func caseVariantAddedProjects() async throws {
        try await withFixture { root, service in
            let projects = root.appendingPathComponent("drive")
            let upper = projects.appendingPathComponent("Team")
            let lower = projects.appendingPathComponent("team")
            let history = try write(upper, ".codex/history.jsonl")
            let log = try write(upper, ".codex/log/run")
            var expected: Set<String> = [history.path, log.path]
            let distinct = !FileManager.default.fileExists(atPath: lower.path)
            if distinct {
                expected.insert(try write(lower, ".codex/log/run").path)
                let linked = lower.appendingPathComponent(".codex/history.jsonl")
                try FileManager.default.linkItem(at: history, to: linked)
                expected.insert(linked.path)
            }
            let roots = [projects.path, upper.path, lower.path, upper.path + "/.codex/log", lower.path + "/.codex/log"]
            for deep in [false, true] {
                for added in [roots, Array(roots.reversed())] {
                    let report = await service.scan(deep: deep, additionalRoots: added)
                    #expect(report.items.count == expected.count && Set(report.items.map(\.path)) == expected)
                    #expect(report.items.totalBytes == (distinct ? 3 : 2) * 4096)
                    #expect(report.items.allSatisfy { $0.protection != nil })
                }
            }
        }
    }

    @Test("Unavailable, symlinked and excluded roots never redirect discovery")
    func invalidRoots() async throws {
        try await withFixture { root, service in
            let hidden = root.appendingPathComponent("outside")
            try write(hidden, "project/.codex/history.jsonl")
            let link = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: hidden)
            let missing = root.path + "/disconnected"
            let report = await service.scan(additionalRoots: [
                missing, link.path + "/project", root.path + "/foo/../outside", "relative",
                root.path + "/.git", root.path + "/.Trash", hidden.path + "\0"
            ])
            #expect(report.items.isEmpty)
            #expect(report.coverage.contains { $0.path == missing && $0.state == .unavailable })
            #expect(report.coverage.contains { $0.path == "relative" && $0.state == .excluded })
            #expect(report.coverage.contains { $0.path == link.path + "/project" && $0.state != .checked })
        }
    }

    @Test("Project instructions protect a surrounding scratch folder, even if added after review",
          arguments: AIRule.projectInstructionDirectories.map { $0 + "/team.md" } + AIRule.projectInstructionFiles)
    func nestedInstructionsInScratch(_ path: String) async throws {
        try await withFixture { root, service in
            let scratch = try write(root, ".codex/tmp/job/log").deletingLastPathComponent()
            try age(scratch)
            let previous = await service.scan()
            let candidate = try #require(previous.items.first)
            #expect(candidate.blockedReason == nil)
            let instructions = try write(scratch, path)
            try age(scratch)
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                let job = try #require(report.items.first { $0.path == scratch.path })
                #expect(job.protection != nil && job.project == "job")
                await #expect(throws: (any Error).self) { try await service.remove(job) }
            }
            await #expect(throws: (any Error).self) { try await service.remove(candidate) }
            #expect(FileManager.default.fileExists(atPath: instructions.path))
        }
    }

    @Test("AI project markers provide context without collecting instructions or settings")
    func localProjects() async throws {
        try await withFixture { root, service in
            try write(root, "Team/AGENTS.md")
            try write(root, "Team/.cursor/rules/team.mdc")
            try write(root, "Team/.cursor/settings.json")
            try write(root, "Team/.cursor/worktrees/topic/data")
            try write(root, "Team/.aider.tags.cache.v4/index")
            try write(root, "Team/.aider.tags.cache.vbackup/unrelated")
            try write(root, "Team/.codex/sessions/history.jsonl")
            try write(root, "Team/Library/.git")
            let nested = try write(root, "Team/Library/.aider.chat.history.md")
            let report = await service.scan(deep: true)
            #expect(report.items.count == 4)
            for item in report.items {
                #expect(item.project == (item.path == nested.path ? "Library" : "Team"))
                #expect(item.discovery != nil && item.protection != nil)
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
        }
    }

    @Test("New AI project markers are rechecked before moving a previously eligible item")
    func newProjectMarker() async throws {
        try await withFixture { root, service in
            let file = try write(root, "Example/.codex/history.jsonl")
            let before = await service.scan(deep: true)
            let reviewed = try #require(before.items.first)
            #expect(reviewed.blockedReason == nil)
            try write(root, "Example/CLAUDE.md")
            await #expect(throws: (any Error).self) { try await service.remove(reviewed) }
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("Scratch inherits a single worktree project without guessing between several")
    func worktreeProject() async throws {
        try await withFixture { root, service in
            try write(root, "apptec-agent/run/worktrees/Example/feature/.git")
            let scratch = try write(root, "apptec-agent/run/scratch/log").deletingLastPathComponent()
            try age(scratch)
            let first = await service.scan()
            let item = try #require(first.items.first { $0.path == scratch.path })
            #expect(item.project == "Example" && item.blockedReason == nil)
            try write(root, "apptec-agent/run/worktrees/Other/feature/.git")
            let second = await service.scan()
            let updated = try #require(second.items.first { $0.path == scratch.path })
            #expect(updated.project == nil)
            #expect(second.items.allSatisfy { $0.project == nil })
            try await service.remove(updated)
        }
    }

    @Test("Deep scan recognizes renamed homes and detached databases without overlapping matches")
    func renamedHomes() async throws {
        try await withFixture { root, service in
            let codex = try [
                "offline/state_5.sqlite", "offline/sessions/year/session.jsonl",
                "offline/archived_sessions/rollout-2025-02-15.jsonl", "offline/generated_images/image.png"
            ].map { try write(root, $0).path }
            let cache = try write(root, "offline/cache/entry/opencode.db-wal").deletingLastPathComponent()
            try age(cache)
            let claude = try [
                "copy/history.jsonl", "copy/projects/project/session.jsonl", "copy/file-history/backup", "copy/debug/log"
            ].map { try write(root, $0).path }
            let database = try write(root, "archives/opencode.db")
            let companion = try write(root, "elsewhere/logs_2.sqlite-journal")
            for path in ["offline/auth.json", "offline/sessions/notes.md", "copy/projects/memory.md",
                         "other/history.jsonl", "other/projects/data.jsonl", "other/sessions/data.jsonl",
                         "other/cache/file", "other/opencode.db.old", "other/unrelated.sqlite-wal",
                         "other/session-store.db", "other/session-store.db-wal", "other/session-store.db-journal"] {
                try write(root, path)
            }
            let normal = await service.scan()
            #expect(normal.items.isEmpty)
            let report = await service.scan(deep: true)
            let expected = codex + claude + [cache.path, database.path, companion.path]
            #expect(report.warnings.isEmpty)
            #expect(report.items.count == expected.count)
            #expect(report.items.totalBytes == Int64(expected.count * 4096))
            #expect(Set(report.items.map(\.path)) == Set(expected))
            for item in report.items {
                let tool = item.path == database.path ? "OpenCode" : (claude.contains(item.path) ? "Claude Code" : "Codex")
                #expect(item.tool == tool)
                #expect(item.protection != nil)
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Trashed").path))
        }
    }

    @Test("A newly recognized copied home blocks a previously reviewed nested session")
    func renamedHomeRecheck() async throws {
        try await withFixture { root, service in
            let file = try write(root, "archive/sessions/backup/.codex/sessions/month/session.jsonl")
            let before = await service.scan(deep: true)
            let reviewed = try #require(before.items.first { $0.path == file.path })
            #expect(reviewed.blockedReason == nil)
            try write(root, "archive/state_5.sqlite-shm")
            let after = await service.scan(deep: true)
            #expect(after.items.count == 2)
            #expect(after.items.allSatisfy { $0.protection != nil })
            await #expect(throws: (any Error).self) { try await service.remove(reviewed) }
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("A new worktrees sibling protects a previously reviewed file inside scratch")
    func pairedWorkspaceRecheck() async throws {
        try await withFixture { root, service in
            let scratch = root.appendingPathComponent("renamed/run/scratch")
            let file = try write(scratch, ".codex/history.jsonl")
            let before = await service.scan(deep: true)
            let reviewed = try #require(before.items.first { $0.path == file.path })
            #expect(reviewed.blockedReason == nil)

            try write(root, "renamed/run/worktrees/project/file")
            let after = await service.scan(deep: true)
            #expect(after.items.map(\.path) == [scratch.path])
            #expect(after.items.first?.protection != nil)
            await #expect(throws: (any Error).self) { try await service.remove(reviewed) }
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Trashed").path))
        }
    }

    @Test("Custom tool homes use dedicated rules only and unavailable deep roots are reported")
    func customHomes() async throws {
        try await withFixture { root, _ in
            let file = try write(root, "custom/sessions/archive.jsonl")
            let cache = try write(root, "alternate/cache/one")
            try write(root, "custom/auth.json")
            try write(root, "alternate/settings.json")
            let service = MacAIService(
                home: root.path, temporaryDirectories: [], deepRoots: [root.path, root.path + "/absent"],
                environment: ["CODEX_HOME": root.path + "/custom/", "CLAUDE_CONFIG_DIR": root.path + "/alternate"]
            ) { _ in Issue.record("Custom tool homes must not be auto-cleaned.") }
            let normal = await service.scan()
            #expect(Set(normal.items.map(\.path)) == [file.path, cache.path])
            #expect(normal.items.allSatisfy { $0.protection != nil })
            let report = await service.scan(deep: true)
            #expect(report.items.count == 2)
            #expect(report.warnings.count == 1)
        }
    }

    @Test("A custom root inside an existing scratch item cannot produce overlapping results")
    func overlappingHomes() async throws {
        try await withFixture { root, _ in
            let custom = root.appendingPathComponent(".codex/tmp/run")
            try write(custom, "sessions/rollout-2025-01-01.jsonl")
            let credential = try write(custom, "auth.json")
            try age(custom.appendingPathComponent("sessions"))
            try age(custom)
            let service = MacAIService(
                home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                environment: ["CODEX_HOME": custom.path]
            ) { _ in Issue.record("Scan must not move files.") }
            let report = await service.scan(deep: true)
            #expect(report.items.map(\.path) == [custom.path])
            let item = try #require(report.items.first)
            #expect(item.protection != nil)
            await #expect(throws: (any Error).self) { try await service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: credential.path))
        }
    }

    @Test("Relocated Copilot, vLLM and OpenClaw homes share only their named read-only stores")
    func sharedAgentHomes() async throws {
        try await withFixture { root, _ in
            let shared = root.appendingPathComponent("shared")
            let environment = ["COPILOT_HOME": shared.path, "VLLM_CACHE_ROOT": shared.path,
                               "OPENCLAW_STATE_DIR": shared.path]
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: environment) { _ in Issue.record("Configured storage reached Trash.") }
            let agent = shared.appendingPathComponent("agents/agents")
            let sessions = try write(agent, "sessions/session.jsonl").deletingLastPathComponent()
            let store = try write(agent, "agent/openclaw-agent.sqlite")
            let journal = try write(agent, "agent/openclaw-agent.sqlite-wal")
            let unrelated = try write(agent, "config/.codex/cache/private").deletingLastPathComponent()
            let cache = try write(shared, "torch_compile_cache/output").deletingLastPathComponent()
            let active = try write(shared, "session-state/run/events.jsonl").deletingLastPathComponent()
            let archived = try write(shared, "history-session-state/old/history").deletingLastPathComponent()
            let commands = try write(shared, "command-history-state/index").deletingLastPathComponent()
            let log = try write(shared, "logs/old.log")
            let db = try ["", "-wal", "-shm", "-journal"].map { try write(shared, "session-store.db" + $0) }
            for path in ["auth.json", "settings.json", "session-store.db.old", "cache/other", "torch_compile_cache-old/file",
                         "agents/agents/agent/auth.json", "agents/agents/config/private.gguf", "agents/main/token",
                         "other/agent/openclaw-agent.sqlite", "other/session-store.db"] {
                try write(shared, path)
            }
            let expected = [sessions, store, journal, cache, active, archived, commands, log] + db
            let quick = await service.scan()
            let roots = [shared.path, agent.path, cache.path]
            let deep = await service.scan(deep: true, additionalRoots: roots)
            let chosen = await service.scanFolders(roots)
            for report in [quick, deep, chosen] {
                #expect(report.warnings.isEmpty && report.items.count == expected.count)
                #expect(Set(report.items.map(\.path)) == Set(expected.map(\.path)))
                #expect(report.items.totalBytes == Int64(expected.count * 4096))
                #expect(Set(report.items.map(\.tool)) == ["GitHub Copilot", "OpenClaw", "vLLM"])
                #expect(report.items.allSatisfy { $0.protection != nil })
            }
            let oneAgent = await service.scanFolders([agent.path])
            #expect(Set(oneAgent.items.map(\.path)) == [sessions.path, store.path, journal.path])
            #expect(oneAgent.items.allSatisfy { $0.fingerprint.isEmpty })
            let settings = await service.scanFolders([unrelated.path])
            #expect(settings.items.isEmpty)
        }
    }

    @Test("Nested agent and XDG cache overrides do not duplicate transcripts or compiled caches")
    func nestedAgentHomes() async throws {
        try await withFixture { root, _ in
            let sessions = root.appendingPathComponent(".codex/sessions")
            let custom = sessions.appendingPathComponent("copied")
            let original = try write(sessions, "ordinary.jsonl")
            let run = try write(custom, "session-state/run/event.jsonl").deletingLastPathComponent()
            let state = try write(custom, "state/agents/demo/sessions/chat.jsonl").deletingLastPathComponent()
            let cache = try write(custom, "cache/vllm/torch_compile_cache/data").deletingLastPathComponent()
            try write(custom, "state/agents/demo/metadata/private.jsonl")
            try write(custom, "other.jsonl")
            let environment = ["COPILOT_HOME": custom.path, "OPENCLAW_STATE_DIR": custom.path + "/state",
                               "XDG_CACHE_HOME": custom.path + "/cache", "VLLM_CACHE_ROOT": custom.path + "/cache/vllm"]
            let service = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                                       environment: environment) { _ in Issue.record("Nested storage reached Trash.") }
            let quick = await service.scan()
            let deep = await service.scan(deep: true)
            let chosen = await service.scanFolders([sessions.path, custom.path])
            for report in [quick, deep, chosen] {
                #expect(report.items.count == 4 && report.items.totalBytes == 4 * 4096)
                #expect(Set(report.items.map(\.path)) == [original.path, run.path, state.path, cache.path])
                #expect(report.items.allSatisfy { $0.path == original.path || $0.protection != nil })
            }
            #expect(quick.items.first { $0.path == original.path }?.blockedReason == nil)
        }
    }

    @Test("Agent home overrides reject unsafe paths and use distinct comparable history scopes")
    func agentHomeScopes() async throws {
        try await withFixture { root, _ in
            let home = root.appendingPathComponent("home")
            let shared = root.appendingPathComponent("store")
            let alias = root.appendingPathComponent("link")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try write(shared, "session-store.db")
            try write(shared, "agents/demo/sessions/transcript.jsonl")
            try write(shared, "torch_compile_cache/data")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: shared)
            let variables = [("COPILOT_HOME", ".copilot"), ("VLLM_CACHE_ROOT", ".cache/vllm"),
                             ("OPENCLAW_STATE_DIR", ".openclaw")]
            func scanner(_ env: [String: String]) -> MacAIService {
                MacAIService(home: home.path, temporaryDirectories: [], environment: env) { _ in
                    Issue.record("An invalid override must not enable removal.")
                }
            }
            func key(_ service: MacAIService) -> String {
                AIHistory.key(for: .mac, mode: .quick, roots: [], overrides: service.historyOverrides)
            }
            let baseline = key(scanner([:]))
            var keys = Set<String>()
            for (variable, standard) in variables {
                let custom = key(scanner([variable: shared.path]))
                keys.insert(custom)
                #expect(custom != baseline && !custom.contains(shared.path))
                #expect(custom == key(scanner([variable: MacAIService.physicalPath(shared.path) + "/"])))
                #expect(baseline == key(scanner([variable: home.path + "/" + standard])))
                for path in ["relative", root.path + "/foo/../store", root.path + "/./store", shared.path + "\0",
                             root.path + "/.GiT/store", root.path + "/.Trash/store", root.path + "/.Trashes/store"] {
                    #expect(key(scanner([variable: path])) == baseline)
                }
            }
            #expect(keys.count == variables.count)
            let linked = scanner(Dictionary(uniqueKeysWithValues: variables.map { ($0.0, alias.path) }))
            let report = await linked.scan()
            #expect(report.items.isEmpty && report.coverage.contains { $0.state == .excluded })
        }
    }

    @Test("A temporary directory used as an agent home never exposes all its children")
    func temporaryToolHome() async throws {
        try await withFixture { root, _ in
            let custom = root.appendingPathComponent("tmp/codex")
            try write(custom, "auth.json")
            let history = try write(custom, "sessions/old.jsonl")
            let service = MacAIService(
                home: root.path, temporaryDirectories: [root.path + "/tmp"], deepRoots: [root.path],
                environment: ["CODEX_HOME": custom.path]
            ) { _ in Issue.record("Must not move a credential.") }
            let report = await service.scan(deep: true)
            #expect(report.items.map(\.path) == [history.path])
        }
    }

    @Test("An override above the user home cannot hide unrelated projects or classify shared folders")
    func broadAgentOverrides() async throws {
        try await withFixture { root, _ in
            let shared = root.appendingPathComponent("shared")
            let home = shared.appendingPathComponent("home")
            let alias = root.appendingPathComponent("linked")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: shared)
            let history = try write(shared, "project/.codex/history.jsonl")
            try write(shared, "session-state/other/data")
            try write(shared, "agents/example/sessions/data")
            try write(shared, "torch_compile_cache/data")
            for path in [shared.path, alias.path] {
                let environment = ["COPILOT_HOME": path, "OPENCLAW_STATE_DIR": path, "VLLM_CACHE_ROOT": path]
                let service = MacAIService(home: home.path, temporaryDirectories: [], deepRoots: [root.path],
                                           environment: environment) { _ in Issue.record("Unexpected removal.") }
                let report = await service.scan(deep: true)
                #expect(service.historyOverrides.isEmpty)
                #expect(report.items.map(\.path) == [history.path])
            }
        }
    }

    @Test("Splitting a session must never expose credentials beside worktrees")
    func reservedSession() async throws {
        try await withFixture { root, _ in
            let agent = root.appendingPathComponent("apptec-agent/run")
            let credential = try write(agent, "auth.json")
            try write(agent, "worktrees/file")
            try write(agent, "scratch/data")
            try age(agent.appendingPathComponent("worktrees"))
            try age(agent.appendingPathComponent("scratch"))
            try age(agent)
            for environment in [[:], ["CODEX_HOME": agent.path]] {
                let service = MacAIService(home: root.path, temporaryDirectories: [root.path],
                                           deepRoots: [root.path], environment: environment) { _ in
                    Issue.record("A configured home cannot be removed.")
                }
                let report = await service.scan(deep: true)
                #expect(!report.items.contains { $0.path == credential.path })
                if !environment.isEmpty {
                    let item = try #require(report.items.first)
                    #expect(item.protection != nil)
                    await #expect(throws: (any Error).self) { try await service.remove(item) }
                }
            }
        }
    }

    @Test("Temporary credentials stay protected without inherited environment variables")
    func orphanedCredentials() async throws {
        try await withFixture { root, service in
            let credential = try write(root, "codex/auth.json")
            let nested = try write(root, "claude/project/.credentials.json")
            try age(nested.deletingLastPathComponent())
            let report = await service.scan()
            #expect(report.items.count == 2)
            for item in report.items {
                #expect(item.protection != nil)
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
            #expect(FileManager.default.fileExists(atPath: credential.path))
            #expect(FileManager.default.fileExists(atPath: nested.path))
        }
    }

    @Test("Recursive sessions never absorb a nested agent home")
    func nestedHome() async throws {
        try await withFixture { root, service in
            let backup = try write(root, ".codex/sessions/codex/db-backups/recovery.jsonl")
            let history = try write(root, ".codex/sessions/codex/history.jsonl")
            try write(root, ".codex/sessions/codex/auth.json")
            try age(backup)
            let before = await service.scan()
            let selected = try #require(before.items.first { $0.path == backup.path })
            let nested = MacAIService(
                home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                environment: ["CODEX_HOME": root.path + "/.codex/sessions/codex"]
            ) { _ in Issue.record("Attempted to remove a backup") }
            for deep in [false, true] {
                let after = await nested.scan(deep: deep)
                #expect(after.items.count == 2)
                #expect(Set(after.items.map(\.path)) == [backup.path, history.path])
                #expect(after.items.allSatisfy { $0.protection != nil })
            }
            await #expect(throws: (any Error).self) { try await nested.remove(selected) }
        }
    }

    @Test("Shared overrides retain distinct rules and cannot be reinterpreted during deep scan")
    func sharedOverride() async throws {
        try await withFixture { root, _ in
            let custom = root.appendingPathComponent("relocated/.claude/projects")
            let history = try write(custom, "history.jsonl")
            let log = try write(custom, "debug/log")
            try write(custom, "other.jsonl")
            let service = MacAIService(
                home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                environment: ["CODEX_HOME": custom.path, "CLAUDE_CONFIG_DIR": custom.path]
            ) { _ in Issue.record("Configured homes are read-only.") }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(report.items.count == 2)
                #expect(Set(report.items.map(\.path)) == [history.path, log.path])
                #expect(report.items.allSatisfy { $0.protection != nil })
            }
        }
    }

    @Test("Overridden temporary roots keep sibling discovery without counting a home twice")
    func temporaryOverride() async throws {
        try await withFixture { root, _ in
            let temporary = root.appendingPathComponent("T")
            let history = try write(temporary, "codex/history.jsonl")
            let debug = try write(temporary, "claude-501/debug/log")
            let other = try write(temporary, "claude-502/data")
            let service = MacAIService(
                home: root.path, temporaryDirectories: [temporary.path], deepRoots: [root.path],
                environment: ["CODEX_HOME": temporary.path + "/codex",
                              "CLAUDE_CONFIG_DIR": temporary.path + "/claude-501"]
            ) { _ in Issue.record("Must not move files.") }
            let report = await service.scan(deep: true)
            #expect(Set(report.items.map(\.path)) == [history.path, debug.path, other.deletingLastPathComponent().path])
            #expect(report.items.totalBytes == 3 * 4096)
            #expect(report.items.allSatisfy { $0.protection != nil })
        }
    }

    @Test("Credential and configuration markers protect non-scratch artifacts too")
    func protectedArtifacts() async throws {
        try await withFixture { root, service in
            let cache = try write(root, ".codex/cache/auth.json")
            let output = try write(root, ".codex/generated_images/export/.credentials.json")
            let ordinary = try write(root, ".codex/cache/ordinary")
            try age(output.deletingLastPathComponent())
            let report = await service.scan()
            let protected = report.items.filter { $0.protection != nil }
            #expect(Set(protected.map(\.path)) == [cache.path, output.deletingLastPathComponent().path])
            #expect(report.items.filter { $0.blockedReason == nil }.map(\.path) == [ordinary.path])
            for item in protected {
                await #expect(throws: (any Error).self) { try await service.remove(item) }
            }
        }
    }

    @Test("Deep matches surrounding a configured home do not duplicate protected data")
    func deepAggregateOverlap() async throws {
        try await withFixture { root, _ in
            let custom = root.appendingPathComponent("other/.codex/cache/shared/state")
            let history = try write(custom, "history.jsonl")
            let shared = custom.deletingLastPathComponent()
            try write(shared, "another.bin")
            let cache = try write(root, "other/.codex/cache/ordinary")
            let service = MacAIService(
                home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                environment: ["CODEX_HOME": custom.path]
            ) { _ in Issue.record("Must not move files.") }
            let report = await service.scan(deep: true)
            #expect(Set(report.items.map(\.path)) == [history.path, shared.path, cache.path])
            #expect(report.items.totalBytes == 3 * 4096)
            let parent = try #require(report.items.first { $0.path == shared.path })
            #expect(parent.bytes == 4096 && parent.protection != nil)
        }
    }

    @Test("An outer transcript rule can be registered after an inner home")
    func nestedOverrides() async throws {
        try await withFixture { root, _ in
            let team = root.appendingPathComponent("team")
            let codex = team.appendingPathComponent("projects/codex")
            let history = try write(codex, "history.jsonl")
            let other = try write(team, "projects/other/conversation.jsonl")
            try write(codex, "unrelated.jsonl")
            let service = MacAIService(
                home: root.path, temporaryDirectories: [], deepRoots: [root.path],
                environment: ["CODEX_HOME": codex.path, "CLAUDE_CONFIG_DIR": team.path]
            ) { _ in Issue.record("Configured data is read-only.") }
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                #expect(Set(report.items.map(\.path)) == [history.path, other.path])
                #expect(report.items.count == 2)
                #expect(report.items.allSatisfy { $0.protection != nil })
            }
        }
    }

    @Test("Inaccessible session branches do not hide readable siblings")
    func incompleteSessions() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let first = try write(root, ".codex/sessions/2024/old.jsonl").deletingLastPathComponent()
            let second = try write(root, ".codex/sessions/2025/old.jsonl").deletingLastPathComponent()
            let readable = try write(root, ".codex/sessions/2026/current.jsonl")
            defer {
                for url in [first, second] {
                    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                }
            }
            for url in [first, second] {
                try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            }
            let report = await service.scan()
            #expect(report.items.map(\.path) == [readable.path])
            #expect(report.warnings.count == 2)
            try await service.remove(try #require(report.items.first))
        }
    }

    @Test("Incomplete aggregates report partial sizes and stay protected")
    func incompleteAggregate() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let locked = try write(root, ".codex/tmp/job/locked/data").deletingLastPathComponent()
            try write(root, ".codex/tmp/job/other")
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
            let report = await service.scan()
            let item = try #require(report.items.first)
            #expect(item.bytes == 4096)
            #expect(item.protection != nil)
            #expect(!report.warnings.isEmpty)
        }
    }

    private func age(_ url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
    }

    @discardableResult
    private func write(_ root: URL, _ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: url)
        try age(url)
        return url
    }

    @Test("Links across tools count once in totals, chart, projects, history and exports")
    func sharedStorage() async throws {
        try await withFixture { root, service in
            let original = try write(root, ".codex/log/first")
            let folder = root.appendingPathComponent(".claude/cache/job")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["second", "third"] {
                try FileManager.default.linkItem(at: original, to: folder.appendingPathComponent(name))
            }
            let report = await service.scan()
            let items = report.items
            #expect(items.count == 2)
            #expect(items.allSatisfy { $0.bytes == 4096 && [$0].totalBytes == 4096 })
            #expect(items.totalBytes == 4096)
            #expect(AIGroup.make(from: items, query: "", kind: nil).map(\.bytes).reduce(0, +) == 4096)
            #expect(AIProject.make(from: items).map(\.bytes).reduce(0, +) == 4096)
            let chart = AIStorageChart.slices(for: items, total: items.totalBytes)
            #expect(chart.last?.end == 1)
            var history = AIHistory()
            history.record(report, key: "test")
            #expect(history.samples.first?.bytes == 4096)
            let summary = AIShareReport(reports: [report], incomplete: false, mode: .quick, dockerDiscovery: .excluded)
            #expect(summary.summaries.map(\.allocatedBytes).reduce(0, +) == 4096)
        }
    }

    @Test("Lists only dedicated artifacts and moves exactly one reviewed item")
    func selectiveRemoval() async throws {
        try await withFixture { root, service in
            let session = try write(root, ".codex/sessions/2025/01/a '\n.jsonl")
            let other = try write(root, ".codex/archived_sessions/other.jsonl")
            let cache = try write(root, "Library/Application Support/Cursor/Code Cache/data")
            let history = try write(root, ".claude/projects/project/session.jsonl")
            let memory = try write(root, ".claude/projects/project/memory/MEMORY.md")
            let credentials = try write(root, ".codex/auth.json")
            try write(root, ".cache/unrelated/file")

            let report = await service.scan()
            #expect(report.warnings.isEmpty)
            #expect(Set(report.items.map(\.path)) == [
                session.path, other.path, history.path, cache.deletingLastPathComponent().path
            ])
            let item = try #require(report.items.first { $0.path == session.path })
            #expect(item.bytes == 4096)
            #expect(item.modified == old)
            #expect(item.blockedReason == nil)
            try await service.remove(item)
            #expect(!FileManager.default.fileExists(atPath: session.path))
            for url in [other, history, memory, credentials, cache, root.appendingPathComponent("Trashed")] {
                #expect(FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    @Test("Protects active trees and Git work while allowing separate scratch cleanup")
    func protectedWork() async throws {
        try await withFixture { root, service in
            let file = try write(root, "apptec-agent/session/scratch/data")
            let scratch = file.deletingLastPathComponent()
            try FileManager.default.linkItem(at: file, to: scratch.appendingPathComponent("hardlink"))
            try age(scratch)
            let marker = try write(root, "apptec-agent/session/worktrees/repository/.git")
            let notes = try write(root, "apptec-agent/session/notes")
            let active = try write(root, "apptec-agent/other/nested/data")
            try Data(count: 4096).write(to: active)
            try age(active.deletingLastPathComponent())
            try age(root.appendingPathComponent("apptec-agent/other"))
            try write(root, ".codex/tmp/project/.git/config")

            let report = await service.scan()
            #expect(report.items.count == 4)
            let item = try #require(report.items.first { $0.path == scratch.path })
            #expect(item.bytes == 4096)
            #expect(item.blockedReason == nil)
            for protected in report.items where protected != item {
                #expect(protected.blockedReason != nil)
                await #expect(throws: (any Error).self) { try await service.remove(protected) }
            }
            try await service.remove(item)
            #expect(!FileManager.default.fileExists(atPath: scratch.path))
            #expect(FileManager.default.fileExists(atPath: marker.path))
            #expect(FileManager.default.fileExists(atPath: notes.path))
            #expect(FileManager.default.fileExists(atPath: active.path))
        }
    }

    @Test("Rejects same-size changes under a selected folder even if timestamps are restored")
    func staleChild() async throws {
        try await withFixture { root, service in
            let child = try write(root, "apptec-agent/session/data")
            let parent = child.deletingLastPathComponent()
            try age(parent)
            let report = await service.scan()
            let item = try #require(report.items.first)
            #expect(item.blockedReason == nil)
            try Data(repeating: 1, count: 4096).write(to: child, options: .atomic)
            try age(child)
            try age(parent)
            await #expect(throws: (any Error).self) { try await service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: child.path))
        }
    }

    @Test("Skips Git roots and nested worktrees, including markers added after review")
    func gitAncestors() async throws {
        try await withFixture { root, service in
            let selected = try write(root, ".codex/sessions/live/src/data.jsonl")
            try write(root, ".codex/sessions/project/src/fixtures.jsonl")
            try write(root, ".codex/sessions/project/.git/HEAD")
            try write(root, ".codex/archived_sessions/worktree/data.jsonl")
            try write(root, ".codex/archived_sessions/worktree/.GiT")
            try write(root, ".codex/tmp/.git")
            try write(root, ".codex/tmp/important")
            try write(root, ".claude/projects/.git/config")
            try write(root, ".claude/projects/history.jsonl")
            let report = await service.scan()
            #expect(report.items.map(\.path) == [selected.path])
            #expect(report.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/sessions/project") })
            #expect(AIHistory.complete(report))
            let item = try #require(report.items.first)
            try write(root, ".codex/sessions/live/src-sibling/other.jsonl")
            try write(root, ".codex/sessions/live/.GiT")
            let changed = await service.scan()
            #expect(changed.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/sessions/live") })
            await #expect(throws: (any Error).self) { try await service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: selected.path))
        }
    }

    @Test("Skips symlink roots, leaf links and directories swapped after review")
    func symlinks() async throws {
        try await withFixture { root, service in
            let fm = FileManager.default
            let session = try write(root, ".codex/sessions/actual.jsonl")
            let parent = session.deletingLastPathComponent()
            try fm.createSymbolicLink(at: parent.appendingPathComponent("link.jsonl"), withDestinationURL: session)
            try fm.createSymbolicLink(at: root.appendingPathComponent(".claude"),
                                      withDestinationURL: root.appendingPathComponent("outside"))
            let outside = try write(root, "outside/projects/extra.jsonl")
            let report = await service.scan()
            #expect(report.items.map(\.path) == [session.path])
            #expect(report.coverage.contains { $0.state == .excluded && $0.path.hasSuffix("/link.jsonl") })
            #expect(report.coverage.contains { $0.state == .excluded && $0.path.contains("/.claude/") })
            #expect(AIHistory.complete(report))
            let item = try #require(report.items.first)
            let relocated = root.appendingPathComponent("moved")
            try fm.moveItem(at: parent, to: relocated)
            try fm.createSymbolicLink(at: parent, withDestinationURL: relocated)
            await #expect(throws: (any Error).self) { try await service.remove(item) }
            #expect(FileManager.default.fileExists(atPath: session.path))
            #expect(FileManager.default.fileExists(atPath: outside.path))
        }
    }
}
