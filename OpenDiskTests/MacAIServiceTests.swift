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

    @Test("Every catalog root reaches the Mac inventory exactly once in both modes")
    func catalogCoverage() async throws {
        try await withFixture { root, service in
            var expected: [String: AIRule] = [:]
            for rule in AIRule.homeRules + AIRule.macRules + AIRule.temporaryRules {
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

    @Test("Ollama tags count actual allocated blobs once and expose partial downloads and missing layers")
    func ollamaModels() async throws {
        try await withFixture { root, service in
            let models = root.appendingPathComponent(".ollama/models")
            let shared = String(repeating: "a", count: 64)
            let missing = String(repeating: "b", count: 64)
            try write(models, "blobs/sha256-\(shared)")
            try write(models, "blobs/sha256-\(missing)-partial-0")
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

    @Test("LM Studio files and PyTorch checkpoints use only names and file metadata")
    func localCheckpoints() async throws {
        try await withFixture { root, service in
            try write(root, ".lmstudio/models/acme/demo/small.gguf")
            try write(root, ".lmstudio/models/acme/demo/large.gguf.partial")
            try write(root, ".cache/torch/hub/checkpoints/model.pt")
            try write(root, ".cache/torch/hub/checkpoints/other.pth.part")
            try write(root, ".codex/tmp/irrelevant.bin")
            let report = await service.scan()
            let stores = await AIModelService.inspect(report.items)
            #expect(stores.count == 3)
            #expect(stores.allSatisfy { $0.warning == nil })
            let lm = try #require(stores.first { $0.item.tool == "LM Studio" })
            #expect(lm.versions.map(\.name) == ["demo/small.gguf"])
            #expect(lm.incompleteFiles == 1 && lm.incompleteBytes == 4096)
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
                "backup/.codex/db-backups/recovery", "desktop/Library/Application Support/com.openai.chat/data"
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

    @Test("Cursor rules alone protect a surrounding scratch folder, even if added after review")
    func cursorRulesInScratch() async throws {
        try await withFixture { root, service in
            let scratch = try write(root, ".codex/tmp/job/log").deletingLastPathComponent()
            try age(scratch)
            let previous = await service.scan()
            let candidate = try #require(previous.items.first)
            #expect(candidate.blockedReason == nil)
            let instructions = try write(root, ".codex/tmp/job/.cursor/rules/team.mdc")
            try age(scratch)
            for deep in [false, true] {
                let report = await service.scan(deep: deep)
                let job = try #require(report.items.first { $0.path == scratch.path })
                #expect(job.protection != nil)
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
                         "other/cache/file", "other/opencode.db.old", "other/unrelated.sqlite-wal"] {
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
            let summary = AIShareReport(reports: [report], incomplete: false)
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
            try write(root, ".codex/sessions/live/.git")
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
