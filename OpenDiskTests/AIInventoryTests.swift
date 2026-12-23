import Foundation
import Testing
@testable import OpenDisk

@Suite("AI inventory")
struct AIInventoryTests {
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
