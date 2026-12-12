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
}
