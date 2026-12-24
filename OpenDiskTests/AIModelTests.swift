import Foundation
import Testing
@testable import OpenDisk

@Suite("Model storage accounting")
struct AIModelTests {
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
