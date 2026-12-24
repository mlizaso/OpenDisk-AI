import Darwin
import Foundation
import Testing
@testable import OpenDisk

@Suite("Docker AI cleanup")
struct DockerAIServiceTests {
    private static let id = String(repeating: "a", count: 64)
    private let target = AITarget(id: Self.id, name: "sample", image: "linux")

    @Test("All Linux catalog roots reach the container inventory exactly once")
    func catalogCoverage() async throws {
        let fixture = try Fixture()
        var expected: [String: AIRule] = [:]
        for (base, rules) in [("root", AIRule.homeRules), ("tmp", AIRule.temporaryRules)] {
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

    @Test("Docker reports a bounded deep search without losing the last reachable project")
    func deepProjectLimit() async throws {
        let fixture = try Fixture()
        let found = try fixture.write("workspace/a/b/c/d/e/f/.codex/log/log")
        try fixture.write("workspace/a/b/c/d/e/f/g/.codex/log/too-deep")
        let report = await fixture.service.scan(target, deep: true)
        #expect(report.items.map(\.path) == [found.path])
        #expect(report.coverage.contains { $0.path.hasSuffix("/workspace") && $0.state == .limited })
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

    @Test("A project that is also the container home is counted once and stays read-only")
    func projectHome() async throws {
        let fixture = try Fixture()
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
          arguments: ["timeout", "overflow", "failure", "truncated", "corrupt", "bad batch"])
    func interruptedInventory(_ reason: String) async throws {
        let fixture = try Fixture()
        let first = "/root/.codex/sessions/one.jsonl"
        let second = "/root/.codex/sessions/two.jsonl"
        let row = "1 2 81a4 1 8 5 1600000000 1600000000\n"
        let complete = "0\02\0\(first)\0\(second)\0\(row)\(row)\0"
        var tail = "0\01\0/root/.codex/sessions/unfinished.jsonl\0\(row)"
        switch reason {
        case "timeout": try fixture.write("stall")
        case "failure":
            try fixture.write("failure")
            tail = "end\0"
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
        #expect(report.coverage.contains { $0.state == (limited ? .limited : .unavailable) })
        for item in report.items {
            await #expect(throws: (any Error).self) { try await service.remove(item) }
        }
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
                if [ -f "$fixture/stall" ]; then exec sleep 10; fi
                [ ! -f "$fixture/failure" ] || exit 1
                exit 0
            fi
            shift 6
            export HOME="$fixture/custom user"
            export CODEX_HOME="$fixture/codex state" CLAUDE_CONFIG_DIR="$fixture/claude state"
            export XDG_CACHE_HOME="$fixture/caches"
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
                -e 's|PATH=/bin|PATH=$fixture/bin:/bin|')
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
