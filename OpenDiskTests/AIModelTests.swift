import Foundation
import Testing
@testable import OpenDisk

@Suite("Model storage accounting")
struct AIModelTests {
    @Test("Loose weights show scan metadata only and preserve shared allocation across search and targets")
    func standaloneInventory() async throws {
        let docker = AITarget(id: "test-container", name: "training", image: "fixture")
        func model(_ path: String, target: AITarget = .mac) -> AIItem {
            AIItem(target: target, tool: AIRule.standaloneModelTool, kind: .models, path: path, bytes: 4096,
                   modified: .now, fingerprint: "", protection: "Filename only", linkedBytes: [target.id + "-1": 4096])
        }
        let items = [model("/fixture/do-not-open/weights.gguf"), model("/fixture/backup/weights.gguf"),
                     model("/fixture/backup/weights.gguf", target: docker)]
        let stores = await AIModelService.inspect(items)
        #expect(stores.count == items.count)
        #expect(stores.allSatisfy { $0.isStandalone && $0.warning == nil && $0.versions.isEmpty })
        let inventory = AIModelInventory(stores)
        #expect(inventory.totalBytes == 8192)
        #expect(inventory.matches(.shared, query: "").count == 3)
        #expect(inventory.matches(.limited, query: "").isEmpty)
        #expect(inventory.matches(.standalone, query: "  backup ").count == 2)
        let match = try #require(inventory.matches(.standalone, query: "TRAINING").first)
        #expect(match.item.target == docker)
        #expect(inventory.matches(.downloads, query: "weights").isEmpty)
    }

    @Test("The inspection budget bounds wide sibling lists and includes entries already waiting to be visited")
    func boundedEntries() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let nested = root.appendingPathComponent("z")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("a"))
        for i in 0..<8 { try Data().write(to: nested.appendingPathComponent("\(i)")) }
        let entry = try MacAIService.Entry.read(root.path)
        let rule = AIRule("Hugging Face", .models, "models")
        for limit in [0, 1, 2, 3, 10, 11] {
            var visited = [String]()
            do {
                _ = try entry.item(rule: rule, revalidating: true, excluding: [], entryLimit: limit,
                                   observe: { visited.append($0.name) }) { Issue.record("Unexpected partial inspection") }
                #expect(limit == 11 && visited.count == 11)
            } catch POSIXError.EFBIG {
                #expect(limit < 11)
                // No nested file should be processed when the folder exceeds the remaining budget.
                #expect(visited.count == (limit == 0 ? 0 : limit < 3 ? 1 : 2))
            }
        }
    }

    @Test("Ollama tags with download-like names still protect shared blobs")
    func partialTag() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let models = home.appendingPathComponent(".ollama/models")
        let tags = models.appendingPathComponent("manifests/registry/team/example")
        let blobs = models.appendingPathComponent("blobs")
        try fm.createDirectory(at: tags, withIntermediateDirectories: true)
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        let digest = String(repeating: "a", count: 64)
        let data = Data(repeating: 1, count: 4096)
        try data.write(to: blobs.appendingPathComponent("sha256-" + digest))
        try data.write(to: blobs.appendingPathComponent("sha256-" + digest + "-partial-0"))
        let manifest = Data(#"{"config":{"digest":"sha256:\#(digest)"},"layers":[]}"#.utf8)
        for name in ["latest", "beta-partial-2", "v1.part"] {
            try manifest.write(to: tags.appendingPathComponent(name))
        }
        let service = MacAIService(home: home.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let stores = await AIModelService.inspect(service.scan().items)
        let store = try #require(stores.first)
        #expect(store.warning == nil)
        #expect(store.versions.count == 3)
        #expect(store.incompleteFiles == 1 && store.incompleteBytes > 0)
        #expect(store.sharedBytes > 0)
        #expect(store.versions.allSatisfy { $0.sharedBytes == store.sharedBytes && $0.exclusiveBytes == 0 })

        try Data("invalid".utf8).write(to: tags.appendingPathComponent("beta-partial-2"))
        let refreshed = await AIModelService.inspect(service.scan().items)
        let incomplete = try #require(refreshed.first)
        #expect(incomplete.warning != nil)
        #expect(incomplete.incompleteFiles == 1)
        #expect(incomplete.versions.count == 2 && incomplete.versions.allSatisfy { $0.exclusiveBytes == nil })
    }
}
