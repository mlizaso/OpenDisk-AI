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
        for rules in [AIRule.homeRules + AIRule.macRules, AIRule.temporaryRules] {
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
