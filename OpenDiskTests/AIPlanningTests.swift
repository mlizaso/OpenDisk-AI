import Foundation
import Testing
@testable import OpenDisk

@Suite("Storage insights and cleanup planning")
struct AIPlanningTests {
    private let docker = AITarget(id: "container-id", name: "secret-container", image: "private-image")

    private func sample(_ path: String = "/private/project/session.jsonl", target: AITarget = .mac,
                        kind: AIKind = .sessions, bytes: Int64 = 4_000_000, days: Int = 35,
                        protection: String? = nil) -> AIItem {
        AIItem(target: target, tool: "Codex", kind: kind, path: path, bytes: bytes,
               modified: .now.addingTimeInterval(-Double(days) * 86_400),
               fingerprint: "private-fingerprint", protection: protection)
    }

    @Test("Profiles narrow results without losing protected or out-of-scope selections")
    @MainActor
    func profiles() async throws {
        let workspace = AIWorkspace()
        let prefs = workspace.preferences
        let items = [sample(), sample("/old", kind: .logs), sample("/recent", kind: .caches, days: 8),
                     sample("/active", kind: .scratch, days: 0), sample("/model", kind: .models),
                     sample("/checkout", kind: .scratch, protection: "Git worktree")]
        prefs.plan.profile = .conservative
        #expect(items.filter { prefs.plan.matches($0) }.map(\.path) == ["/old"])
        prefs.plan.profile = .balanced
        #expect(items.filter { prefs.plan.matches($0) }.count == 4)
        prefs.plan.profile = .inactive
        let inactive = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(inactive.visibleIDs.count == 2)
        #expect(inactive.eligibleBytes == 4_000_000)
        prefs.plan = AIPlan(profile: .custom, days: 30, megabytes: 4, categories: [.sessions, .scratch],
                            tool: "Codex", eligibleOnly: true)
        let filtered = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(filtered.visibleIDs == [items[0].id])
        prefs.plan.megabytes = 5
        #expect(!items.contains { prefs.plan.matches($0) })
        #expect(workspace.chosen.isEmpty)
    }

    @Test("Settings survive relaunch, and keep rules include surrounding folders but not siblings")
    @MainActor
    func preferences() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AIWorkspace(defaults: defaults)
        first.preferences.roots = ["/Volumes/External/Example"]
        first.preferences.plan = AIPlan(profile: .custom, days: 70, megabytes: 42, categories: [.logs])
        first.updateKeep { rules in
            rules.projects.insert("MyRepo")
            rules.locations.insert(.init(sample("/tmp/demo/data")))
        }
        let second = AIWorkspace(defaults: defaults)
        #expect(second.preferences.plan == first.preferences.plan)
        #expect(second.preferences.roots == first.preferences.roots)
        #expect(second.protection(sample("/private/tmp/demo/data/foo")) != nil)
        #expect(second.protection(sample("/tmp/demo")) != nil)
        #expect(second.protection(sample("/tmp/demo/data2")) == nil)
        #expect(second.protection(sample("/tmp/demo/data", target: docker)) == nil)
        #expect(second.protection(sample("/projects/MyRepo/.codex/log/example", target: docker)) != nil)
        second.preferences.history.record(AIReport(target: .mac, items: [sample()]), key: "fixture")
        second.preferences.trackHistory = false
        #expect(AIWorkspace(defaults: defaults).preferences.history.samples.isEmpty)
    }

    @Test("History separates deep scans, custom roots and unavailable targets")
    func history() throws {
        var history = AIHistory()
        let quick = AIHistory.key(for: .mac, deep: false, roots: [])
        let deep = AIHistory.key(for: .mac, deep: true, roots: [])
        let custom = AIHistory.key(for: .mac, deep: false, roots: ["/a"])
        #expect(Set([quick, deep, custom]).count == 3)
        let now = Date.now
        let original = AIReport(target: .mac, items: [sample()])
        #expect(history.record(original, key: quick, time: now.addingTimeInterval(-8 * 86_400)) == nil)
        history.record(AIReport(target: .mac, warnings: ["timeout"]), key: quick)
        history.record(AIReport(target: .mac, coverage: [.init(path: "/a", state: .denied, detail: "denied")]), key: quick)
        #expect(history.samples.count == 1)
        #expect(history.record(original, key: deep) == nil)
        let changed = AIReport(target: .mac, items: [sample(bytes: 7_000_000)])
        #expect(history.record(changed, key: quick, time: now.addingTimeInterval(-100)) == 3_000_000)
        #expect(history.record(original, key: quick, time: now) == -3_000_000)
        #expect(history.comparison(key: quick, days: 7)?.previous?.bytes == 4_000_000)
        #expect(history.comparison(key: quick, days: 0)?.previous?.bytes == 7_000_000)
        let data = try JSONEncoder().encode(history)
        #expect(!String(decoding: data, as: UTF8.self).contains("session.jsonl"))
    }

    @Test("Exports include aggregate platform totals only")
    func export() throws {
        let report = AIReport(target: docker, items: [sample(target: docker)], warnings: ["sensitive-warning"])
        let export = AIShareReport(reports: [report], incomplete: false)
        let payload = String(decoding: try JSONEncoder().encode(export), as: UTF8.self)
        for secret in ["private", "secret", "container-id", "session.jsonl", "sensitive-warning", "Codex"] {
            #expect(!payload.contains(secret))
        }
        #expect(!export.complete)
        #expect(export.summaries.first?.platform == "Docker")
        #expect(export.summaries.first?.allocatedBytes == 4_000_000)
    }

    @Test("Name matches stay suggestions, project groups span platforms and selected paths stay distinct")
    func projects() throws {
        let first = sample("/projects/repo/.codex/log/example")
        let second = sample("/src/repo/.codex/log/example", target: docker)
        let items = [first, second]
        #expect(AIDuplicates.candidates(items).count == 1)
        #expect(AIDuplicates.candidates([first, sample("/a/example", bytes: 42)]).isEmpty)
        let projects = AIProject.make(from: items)
        #expect(projects.count == 1)
        #expect(projects.first?.id == "repo")
        #expect(projects.first?.bytes == 8_000_000)
        #expect(projects.first?.groups.count == 2)
        #expect(first.id != second.id)
        #expect(sample("/Users/demo/.codex/log/file").projectName == nil)
    }

    @Test("Explicit file comparison checks content and excludes hard links, changed and protected files")
    func duplicates() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let log = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: log, withIntermediateDirectories: true)
        for name in ["first", "copy", "other", "kept", "changed"] {
            let file = log.appendingPathComponent(name)
            try Data((name == "other" ? "efgh" : "abcd").utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: file.path)
        }
        try fm.linkItem(at: log.appendingPathComponent("first"), to: log.appendingPathComponent("linked"))
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let items = await mac.scan().items
        try #require(items.count == 6)
        #expect(items.compactMap(\.blockedReason).isEmpty)
        try Data("abcd".utf8).write(to: log.appendingPathComponent("changed"))
        let kept = try #require(items.first { $0.path.hasSuffix("/kept") })
        let result = try await AIDuplicates.verify(items, keep: AIKeepRules(locations: [.init(kept)]))
        #expect(result.skipped == 3)
        #expect(result.checked == 3)
        #expect(result.groups.count == 1)
        #expect(result.groups.first?.items.count == 2)
        #expect(result.groups.first?.items.contains { $0.path.hasSuffix("/copy") } == true)
    }

    @Test("Ten thousand rows build bounded chart bands and a complete filter index")
    @MainActor
    func largeInventory() async {
        let items = (0..<10_000).map { sample("/logs/\($0)", kind: .logs) }
        let chart = AIStorageChart.slices(for: items, total: items.totalBytes)
        #expect(chart.count == 1)
        #expect(chart[0].bands.count <= 125)
        let workspace = AIWorkspace()
        let results = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(results.visibleIDs.count == items.count)
        #expect(results.eligibleBytes == items.totalBytes)
    }
}
