import Foundation
import Testing
@testable import OpenDisk

@Suite("Model storage accounting")
struct AIModelTests {
    private func shard(_ path: String, target: AITarget = .mac, link: String? = nil) -> AIItem {
        AIItem(target: target, tool: AIRule.standaloneModelTool, kind: .models, path: path, bytes: 4096,
               modified: .now, fingerprint: "", protection: "Filename only",
               linkedBytes: link.map { [target.id + $0: 4096] } ?? [:])
    }

    @Test("Split model discovery stays within a folder and target, returning every part when one matches")
    func splitModels() async throws {
        let remote = AITarget(id: "docker-id", name: "training", image: "linux")
        let all = [
            shard("/a/naïve-model-00004-of-00005.gguf", link: "same"),
            shard("/a/naïve-model-00001-of-00005.gguf", link: "same"),
            shard("/a/naïve-model-00003-of-00005.gguf", target: remote),
            shard("/b/naïve-model-00002-of-00005.gguf"),
            shard("/a/naïve-model-00002-of-00002.safetensors"),
            shard("/a/naïve-model-00001-of-00002.safetensors"),
            shard("/a/naïve-model-00005-of-00006.gguf"),
            shard("/a/monolithic.gguf")
        ]
        let inventory = await AIModelInventory.load(all)
        #expect(inventory.splitModels.count == 5)
        #expect(inventory.totalBytes == 7 * 4096)
        #expect(inventory.matches(.split, query: "").count == 7)
        let complete = try #require(inventory.matchingSets(query: "model.safetensors").first)
        #expect(complete.parts.count == 2 && complete.missing == nil)
        #expect(complete.bytes == 8192)
        let subset = inventory.matchingSets(query: "Mac 00004-of-00005")
        try #require(subset.count == 1)
        #expect(subset[0].parts == [all[1], all[0]])
        #expect(subset[0].missing == "2–3, 5")
        #expect(subset[0].bytes == 4096)
        let docker = try #require(inventory.matchingSets(query: "Docker training").first)
        #expect(docker.parts == [all[2]])
        #expect(docker.missing == "1–2, 4–5")
    }

    @Test("Invalid shard naming is ignored and gaps remain compact even for sparse or very large sets")
    func splitFileNames() throws {
        for file in ["model.gguf", "-00001-of-00002.gguf", "model-00000-of-00010.gguf",
                     "model-00001-of-00001.gguf", "model-00006-of-00002.gguf",
                     "model-2-of-3.gguf", "model-00002-of-00003.safetensors.index.json",
                     "model-00002-of-00003.gguf.part", "model-00001-of-0000X.gguf", "model-00010-of-00012.bin"] {
            #expect(AISplitModel.part(shard("/folder/" + file)) == nil)
        }
        let parts = [2, 4, 6, 8, 9].map { AIModelStore(item: shard("/folder/m-0000\($0)-of-99999.GGUF")) }
        let sparse = try #require(AISplitModel.groups(in: parts).first)
        #expect(sparse.missing == "1, 3, 5, 7, …")
        let lone = try #require(AISplitModel.groups(in: [parts[0]]).first)
        #expect(lone.missing == "1, 3–99999")
    }

    @Test("Split model paths preserve Linux byte identity and never mix managed store rows")
    func distinctModelNames() {
        let target = AITarget(id: "linux", name: "lab", image: "test")
        let first = shard("/caf\u{e9}/model-00001-of-00002.gguf", target: target)
        let second = shard("/cafe\u{301}/model-00002-of-00002.gguf", target: target)
        let managed = AIItem(target: target, tool: "Hugging Face", kind: .models, path: first.path,
                             bytes: 4096, modified: .now, fingerprint: "store", protection: nil)
        let sets = AISplitModel.groups(in: [first, second, managed].map { AIModelStore(item: $0) })
        #expect(sets.count == 2)
        #expect(Set(sets.compactMap(\.missing)) == ["1", "2"])
        #expect(sets.allSatisfy { $0.parts.count == 1 && $0.parts[0].tool == AIRule.standaloneModelTool })
    }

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

    @Test("Only complete Ollama tag sets identify unlisted regular blobs without adding to savings")
    func unlistedBlobs() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let models = home.appendingPathComponent(".ollama/models")
        let tags = models.appendingPathComponent("manifests/registry/team/example")
        let blobs = models.appendingPathComponent("blobs")
        try fm.createDirectory(at: tags, withIntermediateDirectories: true)
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        let config = String(repeating: "a", count: 64)
        let extra = String(repeating: "b", count: 64)
        let linked = String(repeating: "c", count: 64)
        let regular = blobs.appendingPathComponent("sha256-" + extra)
        let payload = Data(repeating: 1, count: 4096)
        for filename in [config, extra, linked, extra + "-partial", String(extra.dropFirst()), "other"] {
            try payload.write(to: blobs.appendingPathComponent("sha256-" + filename))
        }
        try fm.linkItem(at: blobs.appendingPathComponent("sha256-" + linked), to: home.appendingPathComponent("linked"))
        let service = MacAIService(home: home.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        func scan() async throws -> AIModelStore {
            let stores = await AIModelService.inspect(service.scan().items)
            return try #require(stores.first)
        }
        let noTags = try await scan()
        #expect(noTags.unlistedFiles == 0)
        let tag = tags.appendingPathComponent("latest")
        try Data(#"{"config":{"digest":"sha256:\#(config)"},"layers":[]}"#.utf8).write(to: tag)
        let store = try await scan()
        let bytes = try MacAIService.Entry.read(regular.path).info.st_blocks * 512
        #expect(store.unlistedFiles == 1 && store.unlistedBytes == bytes)
        #expect(store.incompleteFiles == 1 && store.versions.first?.exclusiveBytes == bytes)
        let inventory = AIModelInventory([store])
        #expect(inventory.matches(.unlisted, query: "ollama").count == 1)
        #expect(inventory.matches(.unlisted, query: "unrelated").isEmpty)
        #expect(inventory.totalBytes == store.item.bytes)
        let folders = await AIModelService.inspect(service.scanFolders([models.path]).items)
        let limited = try #require(folders.first)
        #expect(limited.warning?.contains("Inventory only") == true)
        #expect(limited.unlistedFiles == 0 && limited.versions.isEmpty)

        try Data(#"{"config":{"digest":"sha256:\#(config)","size":12},"layers":[]}"#.utf8).write(to: tag)
        let missing = try await scan()
        #expect(missing.unlistedFiles == 0 && missing.versions.first?.exclusiveBytes == nil)
        try Data("invalid".utf8).write(to: tag)
        let invalid = try await scan()
        #expect(invalid.warning != nil && invalid.unlistedFiles == 0)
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
