import Foundation
import Testing
@testable import OpenDisk

@Suite("AI inventory")
struct AIInventoryTests {
    @Test("Editor discovery requires a known root, one workspace ID and a dedicated chat folder")
    func editorLocations() throws {
        for storage in [AIRule.macEditorStorage, AIRule.linuxEditorStorage] {
            for editor in storage {
                let root = "/home/person/" + editor.relativePath
                let sessions = try #require(AIRule.editorChatRule(at: root + "/id/chatSessions", storage: storage))
                #expect(sessions.kind == .sessions && sessions.tool == editor.tool && sessions.reviewOnly)
                let logs = try #require(AIRule.editorChatRule(at: root + "/id/GitHub.copilot-chat/debug-logs", storage: storage))
                #expect(logs.kind == .logs && logs.tool == "GitHub Copilot" && logs.reviewOnly)
                for path in ["/chatSessions", "/id/current/chatSessions", "/id/github.other/debug-logs",
                             "/id/transcripts", "/id/storage.json", "/id/GitHub.copilot-chat/globalState"] {
                    #expect(AIRule.editorChatRule(at: root + path, storage: storage) == nil)
                }
            }
        }
    }

    @Test("Standalone weights require a complete model filename and are always inventory-only")
    func standaloneModels() throws {
        for name in ["model.gguf", "Résumé.GgUf", "weights-0002.SAFETENSORS", "模型.safetensors"] {
            let rule = try #require(AIRule.standaloneModel(named: name))
            #expect(rule.tool == "Standalone models")
            #expect(rule.kind == .models && rule.layout == .file && rule.reviewOnly)
            #expect(rule.relativePath == name)
        }
        for name in ["", ".gguf", ".safetensors", "filegguf", "file\u{e}gguf", "file.gguf.part",
                     "model.safetensors.index.json", "file.bin", "file.pt", "/folder/a.gguf", "a\0b.gguf"] {
            #expect(AIRule.standaloneModel(named: name) == nil)
        }
    }

    @Test func rulesHaveDistinctScopedRoots() {
        for rules in [AIRule.homeRules + AIRule.macRules + AIRule.projectRules + AIRule.macEditorStorage,
                      AIRule.homeRules + AIRule.linuxRules + AIRule.projectRules + AIRule.linuxEditorStorage,
                      AIRule.temporaryRules] {
            let paths = rules.map(\.relativePath)
            #expect(Set(paths).count == paths.count)
            for path in paths {
                #expect(!path.hasPrefix("/"))
                #expect(!path.split(separator: "/").contains(".."))
                #expect(!paths.contains { path.hasPrefix($0 + "/") })
            }
        }
        #expect(AIRule.homeRules.allSatisfy { $0.relativePath.contains("/") || $0.layout == .file })
    }

    @Test("Desktop and remote editors report only dedicated global data, with new sources read-only")
    func globalEditorStorage() throws {
        let mac = AIRule.homeRules + AIRule.macRules
        let linux = AIRule.homeRules + AIRule.linuxRules
        let shared = [".vscode-server/data", ".vscode-server-insiders/data", ".cursor-server/data"]
        for (rules, prefix) in [(mac, "Library/Application Support/"), (linux, ".config/")] {
            let desktop = ["Code", "Code - Insiders", "Windsurf", "Cursor"].map { prefix + $0 }
            for root in shared + desktop {
                let base = root + "/User/globalStorage"
                let matches = rules.filter { $0.relativePath.hasPrefix(base + "/") }
                #expect(Set(matches.map { String($0.relativePath.dropFirst(base.count + 1)) }) == [
                    "saoudrizwan.claude-dev/tasks", "rooveterinaryinc.roo-cline/tasks",
                    "kilocode.kilo-code/tasks", "emptyWindowChatSessions", "transferredChatSessions"
                ])
                #expect(matches.allSatisfy { $0.kind == .sessions })
                let allowed = root == "Library/Application Support/Code" ? ["Cline", "Roo Code"] : []
                #expect(matches.filter { !$0.reviewOnly }.map(\.tool) == allowed)
            }
        }
    }

    @Test("ChatGPT quick scans stay within dedicated sandbox paths and keep mixed app stores read-only")
    func sandboxSubfolders() throws {
        let base = "Library/Containers/com.openai.chat/Data/Library/"
        let rules = AIRule.macRules.filter { $0.relativePath.hasPrefix(base) }
        #expect(Set(rules.map { String($0.relativePath.dropFirst(base.count)) }) == [
            "Caches", "Application Support/com.openai.chat", "Logs/com.openai.chat"
        ])
        #expect(rules.allSatisfy { $0.kind == .caches || $0.reviewOnly })
    }

    @Test("Dataset, transfer and compilation caches are protected even inside a larger workspace")
    func extraCacheRules() throws {
        for path in [".cache/huggingface/xet", ".cache/huggingface/datasets", ".cache/huggingface/assets",
                     ".cache/modelscope/hub/datasets", ".cache/vllm/torch_compile_cache"] {
            let rule = try #require(AIRule.homeRules.first { $0.relativePath == path })
            #expect(rule.reviewOnly && rule.kind == .caches && rule.layout == .directory)
            #expect(AIRule.protectedDirectoryPaths.contains(path))
        }
    }

    @Test("Model downloads stay scoped to dedicated folders on both platforms")
    func extraModelRules() throws {
        let rules = AIRule.homeRules + AIRule.macRules
        for path in [".cache/llama.cpp", "Library/Caches/llama.cpp", ".cache/modelscope/hub/models"] {
            let rule = try #require(rules.first { $0.relativePath == path })
            #expect(rule.reviewOnly && rule.kind == .models && rule.layout == .children)
        }
        #expect(!rules.contains { $0.relativePath == ".cache/modelscope" || $0.relativePath == ".cache/modelscope/hub" })
    }

    @Test("Copilot indexes, histories and platform caches are scoped and read-only")
    func copilotStores() throws {
        let rules = AIRule.homeRules + AIRule.macRules
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let path = ".copilot/session-store.db" + suffix
            let rule = try #require(rules.first { $0.relativePath == path })
            #expect(rule.tool == "GitHub Copilot" && rule.kind == .sessions)
            #expect(rule.reviewOnly && rule.layout == .file && !rule.recognizesLooseDatabase)
            #expect(AIRule.protectedStoreNames.contains("session-store.db" + suffix))
        }
        for path in [".copilot/command-history-state", ".cache/copilot", "Library/Caches/copilot"] {
            let rule = try #require(rules.first { $0.relativePath == path })
            #expect(rule.tool == "GitHub Copilot" && rule.reviewOnly && rule.layout == .directory)
        }
        #expect(!rules.contains { $0.relativePath == ".copilot/settings.json" || $0.relativePath == ".copilot" })
        #expect(rules.contains { $0.relativePath == ".codex/state_5.sqlite-wal" && $0.recognizesLooseDatabase })
    }

    @Test("Instruction markers identify projects without appearing in the artifact catalog")
    func projectCatalog() {
        let markers = AIRule.projectMarkers.union(AIRule.projectInstructionFiles).union(AIRule.projectInstructionDirectories)
        let inventory = AIRule.homeRules + AIRule.projectRules + AIRule.macRules + AIRule.linuxRules
        #expect(markers.isDisjoint(with: inventory.map(\.relativePath)))
        #expect(!markers.contains(".github") && !markers.contains(".claude"))
        let python = AIRule.projectCaches.filter { $0.manifest == "pyproject.toml" }
        #expect(Set(python.map(\.rule.relativePath)) == [".pytest_cache", ".mypy_cache", ".ruff_cache"])
        #expect(python.allSatisfy { $0.rule.layout == .directory && $0.rule.reviewOnly && $0.rule.kind == .caches })
    }

    @Test func sessionsExcludeProjectMemoryAndCredentials() throws {
        let rule = try #require(AIRule.homeRules.first { $0.relativePath == ".claude/projects" })
        #expect(rule.layout == .files)
        #expect(rule.acceptsFile("project/session.jsonl"))
        #expect(!rule.acceptsFile("project/memory/MEMORY.md"))
        #expect(!rule.acceptsFile("project/auth.json"))
    }

    @Test("Dedicated worktrees and extra desktop caches are inventory only")
    func readOnlyWorkspacesAndCaches() throws {
        let folders = [".codex/worktrees", ".claude/worktrees"]
        let caches = ["Claude", "Cursor", "Windsurf"].flatMap { tool in
            ["Code Cache", "GPUCache"].map { ".config/\(tool)/\($0)" }
        }
        for path in folders + caches {
            let rule = try #require(AIRule.homeRules.first { $0.relativePath == path })
            #expect(rule.reviewOnly)
            #expect(rule.kind == (folders.contains(path) ? .scratch : .caches))
        }
    }

    @Test func identityPreservesContainerAndFilenameBytes() {
        let other = AITarget(id: "abc", name: "test", image: "image")
        let original = makeItem(path: "/tmp/caf\u{e9}")
        #expect(original.id != makeItem(path: original.path, target: other).id)
        #expect(original.id != makeItem(path: "/tmp/cafe\u{301}").id)
    }

    @Test func recentAndExplicitlyProtectedItemsAreBlocked() {
        #expect(makeItem().blockedReason == nil)
        #expect(makeItem(age: 300).blockedReason != nil)
        #expect(makeItem(age: -1).blockedReason != nil)
        #expect(makeItem(protection: "Mounted").blockedReason == "Mounted")
    }

    private func makeItem(
        path: String = "/tmp/codex/example", target: AITarget = .mac,
        age: TimeInterval = 7200, protection: String? = nil
    ) -> AIItem {
        AIItem(target: target, tool: "Codex", kind: .scratch, path: path, bytes: 1024,
               modified: Date.now.addingTimeInterval(-age), fingerprint: "1", protection: protection)
    }
}
