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

    private func withCopies(_ count: Int, ageStep: TimeInterval = 0,
                            afterTrash: @escaping @Sendable (URL) throws -> Void = { _ in },
                            _ body: (AIWorkspace, [AIItem], AIDuplicates.Result) async throws -> Void) async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let log = home.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: log, withIntermediateDirectories: true)
        for index in 0..<count {
            let file = log.appendingPathComponent("copy-\(index)")
            try Data("same".utf8).write(to: file)
            let time = Date(timeIntervalSince1970: 1_600_000_000 + Double(index) * ageStep)
            try fm.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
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

    @Test("Only a registered group can select older copies and it honors user keeps and later rescans")
    func selectOlder() async throws {
        try await withCopies(4, ageStep: 60) { workspace, items, result in
            let group = try #require(result.groups.first)
            #expect(group.newest == items[3])
            workspace.selectOlderCopies(in: group)
            #expect(workspace.selection.isEmpty)
            try #require(workspace.registerVerified(result))
            workspace.select([items[3]], enabled: true)
            workspace.updateKeep { _ = $0.locations.insert(.init(items[0])) }
            workspace.selectOlderCopies(in: group)
            #expect(Set(workspace.chosen) == [items[1], items[2]])
            #expect(workspace.receipts.isEmpty)
            workspace.start()
            try await waitForScan(workspace)
            workspace.selectOlderCopies(in: group)
            #expect(workspace.selection.isEmpty)
            #expect(workspace.allItems.count == 4)
        }
    }

    @Test("Equal-time duplicate groups pick the same survivor regardless of discovery order")
    func stableNewest() async throws {
        try await withCopies(3) { workspace, items, result in
            let group = try #require(result.groups.first)
            #expect(group.newest == AIDuplicates.Group(items: items.reversed()).newest)
            try #require(workspace.registerVerified(result))
            workspace.selectOlderCopies(in: group)
            #expect(workspace.selection.count == 2)
            #expect(workspace.protectedDuplicateIDs == [group.newest.id])
        }
    }

    @Test("Comparison can omit session history while still checking eligible logs and reporting progress")
    func skipSessions() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        for name in [".codex/log/a", ".codex/log/b", ".codex/sessions/first.jsonl", ".claude/projects/test/b.jsonl"] {
            let file = home.appendingPathComponent(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("same".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        }
        let service = MacAIService(home: home.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let items = await service.scan().items
        try #require(items.count == 4)
        @MainActor final class Recorder { var updates: [AIDuplicates.Progress] = [] }
        let recorder = Recorder()
        let logs = try await AIDuplicates.verify(items, keep: AIKeepRules(), includeSessions: false) {
            recorder.updates.append($0)
        }
        #expect(logs.checked == 2 && logs.skipped == 2)
        #expect(logs.groups.first?.items.allSatisfy { $0.kind == .logs } == true)
        #expect(recorder.updates == [.inspecting(0, total: 4), .comparing(0, total: 2), .rechecking])
        let all = try await AIDuplicates.verify(items, keep: AIKeepRules(), includeSessions: true)
        #expect(all.checked == 4 && all.groups.first?.items.count == 4)
        var safeguards = AIDuplicates.Safeguards()
        safeguards.register(all)
        var request = AIResults.Request(AIWorkspace())
        request.duplicateLimits = safeguards.limits(in: [:])
        let estimate = await AIResults.prepare(items: items, request: request)
        // Each group can be selected on its own. Together, one copy must stay.
        #expect(estimate.eligible.values.flatMap { $0 }.count == 4)
        var proposed = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        safeguards.preserveOne(in: &proposed, previous: [:])
        #expect(estimate.eligibleBytes == Array(proposed.values).totalBytes)

        let selected = Dictionary(uniqueKeysWithValues: items.filter { $0.kind == .sessions }.map { ($0.id, $0) })
        request.duplicateLimits = safeguards.limits(in: selected)
        let updated = await AIResults.prepare(items: items, request: request)
        let remainingLogs = updated.eligible.filter { $0.key.kind == .logs }.values
        #expect(remainingLogs.first?.count == 1)
        #expect(updated.eligibleBytes == estimate.eligibleBytes)
    }

    @Test("A verification scope applies before inspection and never expands to nonmatching siblings")
    func scopedVerification() async throws {
        try await withCopies(4) { workspace, items, full in
            // Two same-name suggestions below two paths should not
            // authorize reading a nonmatching sibling during verification.
            let one = try await AIDuplicates.verify(items, keep: AIKeepRules(), query: "copy-1")
            #expect(one.groups.isEmpty && one.checked == 0 && one.uniqueLengths == 1 && one.skipped == 0)
            let unrelated = try await AIDuplicates.verify(items, keep: AIKeepRules(), query: "Docker")
            #expect(unrelated.checked == 0 && unrelated.uniqueLengths == 0 && unrelated.skipped == 0)
            var matching = items
            matching[0].project = "Research"
            matching[2].project = "Research"
            let selected = try await AIDuplicates.verify(matching, keep: AIKeepRules(), query: " Logs research ")
            #expect(selected.query == "Logs research")
            #expect(selected.checked == 2 && selected.skipped == 0 && selected.uniqueLengths == 0)
            #expect(Set(selected.groups.flatMap(\.items)) == [matching[0], matching[2]])
            #expect(!workspace.registerVerified(selected))
            #expect(workspace.registerVerified(full))
            #expect(workspace.selection.isEmpty)
        }
    }

    @Test("Large duplicate files report bounded byte progress and can stop mid-file")
    func byteProgress() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let logs = home.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        // A sparse fixture exercises a long logical read with little disk use.
        let length: Int64 = 17 * 1024 * 1024
        for name in ["first", "second"] {
            let file = logs.appendingPathComponent(name)
            try Data("data".utf8).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(length))
            try handle.close()
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        }
        let service = MacAIService(home: home.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let items = await service.scan().items
        @MainActor final class Recorder { var updates = [AIDuplicates.Progress]() }
        let recorder = Recorder()
        let result = try await AIDuplicates.verify(items, keep: AIKeepRules()) {
            if case .reading = $0 { recorder.updates.append($0) }
        }
        #expect(result.checked == 2 && result.groups.count == 1)
        let expected = [0, 1].map {
            AIDuplicates.Progress.reading(completed: $0, total: 2, bytes: 16 * 1024 * 1024, length: length)
        }
        #expect(recorder.updates == expected)
        let check = Task {
            try await AIDuplicates.verify(items, keep: AIKeepRules()) { update in
                if case .reading = update { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await check.value }
        #expect(try fm.contentsOfDirectory(atPath: logs.path).count == 2)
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
            let all = await AIResults.prepare(items: items, request: .init(workspace))
            #expect(all.visibleIDs.count == 3)
            #expect(all.eligible.values.flatMap { $0 }.count == 2)
            #expect(items.allSatisfy { workspace.protection($0) == nil })
            let filtered = await AIResults.prepare(items: Array(items.dropFirst()), request: .init(workspace))
            #expect(filtered.eligible.values.flatMap { $0 }.count == 2)
            #expect(filtered.eligibleBytes == Array(items.dropFirst()).totalBytes)
            workspace.select(all.eligible.values.flatMap { $0 }, enabled: true)
            #expect(workspace.chosen.count == 2)
            #expect(workspace.chosen.totalBytes == all.eligibleBytes)
            let bulk = workspace.chosen
            workspace.clear()
            workspace.select(items, enabled: true)
            #expect(workspace.chosen == bulk)
            workspace.start()
            try await waitForScan(workspace)
            let fresh = await AIResults.prepare(items: workspace.allItems, request: .init(workspace))
            #expect(fresh.eligibleBytes == items.totalBytes)
        }
    }

    @Test("The results menu uses the duplicate-safe estimate and refuses stale filters")
    func visibleSelection() async throws {
        try await withCopies(4) { workspace, items, result in
            try #require(workspace.registerVerified(result))
            let all = await AIResults.prepare(items: items, request: .init(workspace))
            #expect(all.eligibleIDs.count == 3)
            workspace.search = "copy-1"
            workspace.selectVisible(all, enabled: true)
            #expect(workspace.selection.isEmpty)
            let one = await AIResults.prepare(items: items, request: .init(workspace))
            workspace.selectVisible(one, enabled: true)
            #expect(workspace.chosen == [items[1]])
            workspace.search = ""
            let latest = await AIResults.prepare(items: items, request: .init(workspace))
            workspace.selectVisible(latest, enabled: true)
            #expect(workspace.selection.count == 3 && workspace.selectionBytes == latest.eligibleBytes)
            #expect(workspace.protectedDuplicateIDs.count == 1)
            workspace.selectVisible(one, enabled: false)
            #expect(workspace.selection.count == 3)
            workspace.search = "copy-1"
            let narrowed = await AIResults.prepare(items: items, request: .init(workspace))
            workspace.selectVisible(narrowed, enabled: false)
            #expect(workspace.selection.count == 2 && workspace.selection[items[1].id] == nil)
            #expect(workspace.receipts.isEmpty)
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
