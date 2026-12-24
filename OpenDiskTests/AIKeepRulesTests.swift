import Foundation
import Testing
@testable import OpenDisk

@Suite("Always keep path identity")
struct AIKeepRulesTests {
    private let composed = "/workspace/caf\u{00e9}"
    private let decomposed = "/workspace/cafe\u{0301}"
    private let container = AITarget(id: "container", name: "worker", image: nil)

    private func item(_ path: String, on target: AITarget) -> AIItem {
        AIItem(target: target, tool: "Codex", kind: .logs, path: path, bytes: 100,
               modified: .distantPast, fingerprint: "fixture", protection: nil)
    }

    @Test("Docker rules distinguish both ancestors and descendants with different UTF-8 bytes")
    func containerPrefixes() {
        let kept = AIKeepRules.Location(target: container, path: composed + "/logs")
        let other = AIKeepRules.Location(target: container, path: decomposed + "/logs")
        #expect(kept.id != other.id)
        #expect(Set([kept, other]).count == 2)
        let index = AIKeepRules.Index(AIKeepRules(locations: [kept]))
        for suffix in ["", "/logs", "/logs/current"] {
            #expect(index.protects(item(composed + suffix, on: container)))
            #expect(!index.protects(item(decomposed + suffix, on: container)))
        }
        #expect(index.protects(item("/workspace", on: container)))
        #expect(!index.protects(item(composed + "/logs-old", on: container)))
    }

    @Test("A saved Docker rule survives a rename and forgetting its differently spelled neighbor")
    @MainActor
    func persistedRules() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = #"{"projects":[],"locations":[{"targetID":"container","name":"original","path":"/workspace/caf\u00e9"}]}"#
        defaults.set(Data(legacy.utf8), forKey: "ai.keep")
        let workspace = AIWorkspace(defaults: defaults)
        let first = AIKeepRules.Location(target: container, path: composed)
        let second = AIKeepRules.Location(target: container, path: decomposed)
        #expect(workspace.preferences.keep.locations == [first])
        workspace.updateKeep { _ = $0.locations.insert(second) }
        let reopened = AIWorkspace(defaults: defaults)
        #expect(reopened.preferences.keep.locations.count == 2)
        reopened.updateKeep { _ = $0.locations.remove(second) }
        let saved = AIPreferences(defaults: defaults)
        #expect(saved.keep.locations == [first])
        #expect(saved.keepIndex.protects(item(composed, on: container)))
        #expect(!saved.keepIndex.protects(item(decomposed, on: container)))
    }

    @Test("Mac rules keep canonical Unicode matching, case folding and Data volume aliases")
    func macAliases() {
        let first = AIKeepRules.Location(target: .mac, path: composed)
        let second = AIKeepRules.Location(target: .mac, path: decomposed)
        #expect(first.id == second.id)
        #expect(Set([first, second]).count == 1)
        let index = AIKeepRules.Index(AIKeepRules(locations: [first]))
        #expect(index.protects(item("/System/Volumes/Data" + decomposed.uppercased() + "/logs", on: .mac)))
        #expect(!index.protects(item(composed, on: container)))
    }
}
