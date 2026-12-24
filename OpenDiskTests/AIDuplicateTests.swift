import Foundation
import Testing
@testable import OpenDisk

@Suite("Verified duplicate cleanup")
@MainActor
struct AIDuplicateTests {
    private func waitForScan(_ workspace: AIWorkspace) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while workspace.busy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!workspace.busy)
    }

    private func withCopies(_ count: Int, afterTrash: @escaping @Sendable (URL) throws -> Void = { _ in },
                            _ body: (AIWorkspace, [AIItem], AIDuplicates.Result) async throws -> Void) async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let log = home.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: log, withIntermediateDirectories: true)
        for index in 0..<count {
            let file = log.appendingPathComponent("copy-\(index)")
            try Data("same".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        }
        let mac = MacAIService(home: home.path, temporaryDirectories: []) { url in
            try FileManager.default.moveItem(at: url, to: home.appendingPathComponent(url.lastPathComponent))
            try afterTrash(log)
        }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: home.appendingPathComponent("absent")))
        workspace.start()
        try await waitForScan(workspace)
        let items = workspace.allItems.sorted { $0.path < $1.path }
        let result = try await AIDuplicates.verify(items, keep: workspace.preferences.keep)
        try #require(items.count == count && result.groups.count == 1 && result.groups[0].items.count == count)
        try await body(workspace, items, result)
    }

    @Test("Final validation discards changed paths and drops singletons")
    func recheckMatches() async throws {
        try await withCopies(3) { _, items, result in
            let fm = FileManager.default
            let edited = items[0]
            try Data("edit".utf8).write(to: URL(fileURLWithPath: edited.path))
            try fm.setAttributes([.modificationDate: edited.modified], ofItemAtPath: edited.path)
            let refreshed = try result.revalidated()
            #expect(refreshed.checked == 2 && refreshed.skipped == 1)
            #expect(Set(refreshed.groups.flatMap(\.items)) == Set(items.dropFirst()))
            try fm.removeItem(atPath: items[1].path)
            #expect(try refreshed.revalidated().groups.isEmpty)
        }
    }

    @Test("Manual, existing and bulk selections preserve one copy across views")
    func preserveOne() async throws {
        try await withCopies(3) { workspace, items, result in
            workspace.select(items, enabled: true)
            try #require(workspace.registerVerified(result))
            #expect(workspace.chosen.count == 2)
            let locked = try #require(items.first { workspace.protection($0) != nil })
            workspace.select([locked], enabled: true)
            #expect(workspace.selection[locked.id] == nil)
            let other = try #require(workspace.chosen.first)
            workspace.select([other], enabled: false)
            workspace.select([locked], enabled: true)
            #expect(workspace.protection(other) != nil)
            #expect(workspace.protection(locked) == nil)
            let results = await AIResults.prepare(items: items, request: .init(workspace))
            #expect(results.eligibleBytes == workspace.chosen.totalBytes)
            #expect(results.eligible.values.flatMap { $0 }.count == 2)
            workspace.clear()
            #expect(workspace.protectedDuplicateIDs.isEmpty)
            workspace.select(items, enabled: true)
            #expect(workspace.chosen.count == 2)
        }
    }

    @Test("A missing or changed survivor stops removal", arguments: [true, false])
    func staleSurvivor(missing: Bool) async throws {
        try await withCopies(2) { workspace, items, result in
            try #require(workspace.registerVerified(result))
            workspace.select([items[1]], enabled: true)
            if missing {
                try FileManager.default.removeItem(atPath: items[0].path)
            } else {
                try Data("edit".utf8).write(to: URL(fileURLWithPath: items[0].path))
            }
            workspace.clean(workspace.chosen)
            try await waitForScan(workspace)
            #expect(workspace.receipts.first?.failure?.contains("No unchanged duplicate") == true)
            #expect(FileManager.default.fileExists(atPath: items[1].path))
        }
    }

    @Test("The final review can leave a different unchanged survivor")
    func narrowedReview() async throws {
        try await withCopies(3) { workspace, items, result in
            try #require(workspace.registerVerified(result))
            workspace.select(Array(items.dropFirst()), enabled: true)
            try FileManager.default.removeItem(atPath: items[0].path)
            workspace.cleanSubset([items[1]], from: workspace.chosen)
            try await waitForScan(workspace)
            #expect(workspace.receipts.count == 1 && workspace.receipts.first?.failure == nil)
            #expect(!FileManager.default.fileExists(atPath: items[1].path))
            #expect(FileManager.default.fileExists(atPath: items[2].path))
        }
    }

    @Test("Every removal rechecks the survivor even after the first succeeds")
    func changedBetweenRemovals() async throws {
        try await withCopies(3, afterTrash: { log in
            try Data("edit".utf8).write(to: log.appendingPathComponent("copy-0"))
        }) { workspace, items, result in
            try #require(workspace.registerVerified(result))
            workspace.select(Array(items.dropFirst()), enabled: true)
            let reviewed = workspace.chosen
            try #require(reviewed.count == 2)
            workspace.clean(reviewed)
            try await waitForScan(workspace)
            #expect(workspace.receipts.count == 2 && workspace.receipts.first?.failure == nil)
            #expect(workspace.receipts.last?.failure?.contains("No unchanged duplicate") == true)
            #expect(!FileManager.default.fileExists(atPath: reviewed[0].path))
            #expect(FileManager.default.fileExists(atPath: reviewed[1].path))
        }
    }
}
