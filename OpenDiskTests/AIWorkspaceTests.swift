import Foundation
import Testing
@testable import OpenDisk

@Suite("AI cleanup workflow")
@MainActor
struct AIWorkspaceTests {
    private func wait(_ workspace: AIWorkspace) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while workspace.busy && ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!workspace.busy)
    }

    @Test("An unavailable Docker inventory makes an empty aggregate scan incomplete")
    func emptyScanWarning() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: root.appendingPathComponent("absent")))
        workspace.start()
        try await wait(workspace)
        let error = try #require(workspace.dockerError)
        #expect(workspace.visibleItems.isEmpty)
        #expect(workspace.visibleWarning == "Docker • " + error)
        workspace.scope = .target(.mac)
        #expect(workspace.visibleWarning == nil)
    }

    @Test("The category at a fixed tap location follows current sizes and breaks ties by kind")
    func chartHitTesting() {
        func item(_ kind: AIKind, _ bytes: Int64) -> AIItem {
            AIItem(target: .mac, tool: "Codex", kind: kind, path: "/" + kind.rawValue,
                   bytes: bytes, modified: .distantPast, fingerprint: "fixture", protection: nil)
        }
        func hit(_ items: [AIItem]) -> AIKind? {
            let slices = AIStorageChart.slices(for: items, total: items.totalBytes)
            return AIStorageChart.kind(at: CGPoint(x: 187, y: 106), in: slices)
        }
        let logs = item(.logs, 4096)
        let caches = item(.caches, 4096)
        #expect(hit([logs]) == .logs)
        #expect(hit([logs, item(.sessions, 8192)]) == .sessions)
        #expect(hit([logs, caches]) == .caches)
        #expect(hit([caches, logs]) == .caches)
    }

    @Test("Only a current, confirmed selection can remove items. Errors survive refresh.")
    func selectiveCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent(".claude/projects/demo")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["active", "changed", "keep", "remove"] {
            let url = folder.appendingPathComponent("\(name).jsonl")
            try Data("history".utf8).write(to: url)
            if name != "active" {
                try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: url.path)
            }
        }
        let trash = root.appendingPathComponent("trashed")
        let mac = MacAIService(home: root.path, temporaryDirectories: []) {
            try FileManager.default.moveItem(at: $0, to: trash)
        }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: root.appendingPathComponent("absent")))
        workspace.start()
        try await wait(workspace)
        #expect(workspace.dockerError != nil)
        #expect(workspace.selection.isEmpty)
        #expect(workspace.visibleItems.count == 4)
        let groups = AIGroup.make(from: workspace.visibleItems, query: "CLAUDE", kind: .sessions)
        let group = try #require(groups.first)
        #expect(group.items.count == 4)
        #expect(group.bytes == workspace.visibleItems.totalBytes)
        workspace.select(group.items, enabled: true)
        #expect(workspace.selection.count == 3)
        let snapshot = workspace.chosen
        let keep = try #require(snapshot.first { $0.path.hasSuffix("/keep.jsonl") })
        workspace.select([keep], enabled: false)
        workspace.clean(snapshot)
        #expect(!workspace.busy)
        #expect(!fm.fileExists(atPath: trash.path))
        try Data("new".utf8).write(to: folder.appendingPathComponent("changed.jsonl"))
        workspace.scope = .containers
        #expect(workspace.visibleItems.isEmpty)
        #expect(workspace.chosen.count == 2)
        workspace.clean(workspace.chosen)
        try await wait(workspace)
        #expect(workspace.selection.isEmpty)
        #expect(workspace.receipts.filter { $0.failure != nil }.count == 1)
        #expect(fm.fileExists(atPath: trash.path))
        workspace.scope = .all
        #expect(Set(workspace.visibleItems.map { ($0.path as NSString).lastPathComponent }) ==
                ["active.jsonl", "changed.jsonl", "keep.jsonl"])
        workspace.select(snapshot, enabled: true)
        #expect(workspace.chosen == [keep])
        workspace.start()
        workspace.stop()
        try await wait(workspace)
        #expect(workspace.cancelled)
        #expect(workspace.selection.isEmpty)
    }

    @Test("Review can only narrow a current selection and respects new keep rules")
    func reviewAndKeep() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["first", "second", "third"] {
            let file = folder.appendingPathComponent(name)
            try Data("log".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: file.path)
        }
        let trash = root.appendingPathComponent("trashed")
        let mac = MacAIService(home: root.path, temporaryDirectories: []) {
            try FileManager.default.moveItem(at: $0, to: trash)
        }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: root.appendingPathComponent("absent")))
        workspace.start()
        try await wait(workspace)
        workspace.select(workspace.allItems, enabled: true)
        let before = workspace.chosen
        try #require(before.count == 3)
        workspace.updateKeep { _ = $0.locations.insert(.init(before[0])) }
        workspace.select(before, enabled: true)
        #expect(workspace.chosen.count == 2)
        workspace.cleanSubset([before[1]], from: before)
        #expect(!workspace.busy)
        workspace.cleanSubset([before[0]], from: workspace.chosen)
        #expect(!workspace.busy)
        workspace.cleanSubset([before[1]], from: workspace.chosen)
        try await wait(workspace)
        #expect(workspace.receipts.count == 1)
        #expect(fm.fileExists(atPath: before[0].path))
        #expect(!fm.fileExists(atPath: before[1].path))
        #expect(fm.fileExists(atPath: before[2].path))
    }

    @Test("Project keeps remember new scratch paths across rescans, ambiguous worktrees and relaunch")
    func keepAmbiguousScratch() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: root)
        }
        func session(_ name: String) throws -> URL {
            let url = root.appendingPathComponent("apptec-agent/\(name)")
            try fm.createDirectory(at: url.appendingPathComponent("worktrees/Example"), withIntermediateDirectories: true)
            let scratch = url.appendingPathComponent("scratch")
            try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7_200)], ofItemAtPath: scratch.path)
            return scratch
        }
        let mac = MacAIService(home: root.path, temporaryDirectories: [root.path]) { _ in
            Issue.record("Unexpected cleanup")
        }
        let docker = DockerAIService(executable: root.appendingPathComponent("absent"))
        let first = try session("first")
        let original = AIWorkspace(mac: mac, docker: docker, defaults: defaults)
        original.start()
        try await wait(original)
        let scratch = try #require(original.allItems.first { $0.path == first.path })
        #expect(scratch.projectName == "Example")
        original.select([scratch], enabled: true)
        #expect(original.chosen == [scratch])
        original.updateKeep { _ = $0.projects.insert("Example") }
        #expect(original.chosen.isEmpty)

        let second = try session("second")
        original.start()
        try await wait(original)
        for url in [first, second] {
            try fm.createDirectory(at: url.deletingLastPathComponent().appendingPathComponent("worktrees/Other"),
                                   withIntermediateDirectories: true)
        }
        let restored = AIWorkspace(mac: mac, docker: docker, defaults: defaults)
        restored.start()
        try await wait(restored)
        let ambiguous = restored.allItems.filter { $0.path == first.path || $0.path == second.path }
        try #require(ambiguous.count == 2)
        #expect(ambiguous.allSatisfy { $0.project == nil && $0.blockedReason == nil })
        #expect(ambiguous.allSatisfy { restored.protection($0) == "Always keep" })
        restored.select(ambiguous, enabled: true)
        #expect(restored.selection.isEmpty)
        restored.updateKeep { _ = $0.locations.insert(.init(scratch)) }
        restored.updateKeep { _ = $0.projects.remove("Example") }
        restored.select(ambiguous, enabled: true)
        #expect(restored.chosen.map(\.path) == [second.path])
        let forgotten = AIPreferences(defaults: defaults)
        #expect(forgotten.keep.protects(scratch))
        let released = try #require(restored.chosen.first)
        #expect(!forgotten.keep.protects(released))
    }

    @Test("An excluded location starts a new baseline instead of reporting its contents as freed")
    func changedCoverage() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent(".codex")
        let logs = home.appendingPathComponent("log")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(count: 8_192).write(to: logs.appendingPathComponent("old"))
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in
            Issue.record("Unexpected cleanup")
        }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: root.appendingPathComponent("absent")))
        workspace.start()
        try await wait(workspace)
        let original = workspace.historyKey(.mac)
        let before = try #require(workspace.preferences.history.comparison(key: original, days: 0))
        #expect(before.current.bytes > 0)
        try Data().write(to: home.appendingPathComponent(".git"))
        workspace.start()
        try await wait(workspace)
        let excluded = workspace.historyKey(.mac)
        #expect(excluded != original)
        let after = try #require(workspace.preferences.history.comparison(key: excluded, days: 0))
        #expect(after.current.bytes == 0)
        #expect(after.previous == nil)
        #expect(fm.fileExists(atPath: logs.appendingPathComponent("old").path))
    }

    @Test("A cancelled discovery cannot claim there are zero containers")
    func cancelledDiscovery() async throws {
        let workspace = AIWorkspace(mac: MacAIService(home: "/nonexistent", temporaryDirectories: []) { _ in },
                                    docker: DockerAIService(executable: URL(filePath: "/nonexistent")))
        workspace.start()
        workspace.stop()
        try await wait(workspace)
        #expect(workspace.dockerStatus == "Docker not checked")
        #expect(workspace.preferences.history.samples.isEmpty)
    }
}
