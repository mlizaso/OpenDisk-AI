import Foundation
import Testing
@testable import OpenDisk

@Suite("File changes")
struct AIPinnedScanTests {
    private typealias Location = AIPinnedScan.Location
    private let container = AITarget(id: "box-id", name: "old-name", image: "image")
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func item(_ path: String, bytes: Int64, target: AITarget = .mac, link: String? = nil) -> AIItem {
        AIItem(target: target, tool: "Codex", kind: .logs, path: path, bytes: bytes, modified: start,
               fingerprint: "not-for-storage", protection: nil, linkedBytes: link.map { [$0: bytes] } ?? [:])
    }

    private func location(_ items: [AIItem], target: AITarget = .mac, scope: String = "same", later: Bool = true) -> Location {
        Location(target: target, scope: scope, checked: start.addingTimeInterval(later ? 20 : 0), items: items)
    }

    @Test("Path and size changes include zero-byte paths and ignore changes in hard-link attribution")
    func paths() async throws {
        let original = [
            item("/existing", bytes: 8), item("/smaller", bytes: 25), item("/old", bytes: 0),
            item("/alias", bytes: 42, link: "link"), item("/lost", bytes: 2)
        ]
        let current = [
            item("/existing", bytes: 24), item("/smaller", bytes: 5), item("/new", bytes: 0),
            item("/alias", bytes: 42, link: "link"), item("/a", bytes: 42, link: "link")
        ]
        let pin = AIPinnedScan(mode: .quick, locations: [location(original, later: false)])
        let changes = try await pin.compare(with: [location(current)])
        #expect(changes.compared == 1 && changes.waiting == 0)
        #expect(changes.beforeBytes == 77 && changes.afterBytes == 71 && changes.netBytes == -6)
        #expect(changes.rows.map(\.delta) == [42, -20, 16, -2, 0, 0])
        #expect(!changes.rows.contains { $0.item.path == "/alias" })
        #expect(changes.matching(.added, query: "CodeX").count == 2)
        #expect(changes.matching(.missing, query: "lost").map(\.delta) == [-2])
        #expect(changes.matching(.larger, query: "").first?.item.path == "/existing")
        #expect(changes.matching(.smaller, query: "SMALLER").first?.delta == -20)
        #expect(changes.matching(.smaller, query: "").first?.before == 25)
        #expect(changes.matching(.larger, query: "").first?.before == 8)
        #expect(changes.matching(.missing, query: "lost").first?.before == 2)
        #expect(changes.matching(.added, query: "").allSatisfy { $0.before == nil })
        let focus = AIResultFocus.changes(Set(changes.rows.filter(\.current).map(\.id)))
        #expect(current.filter(focus.includes).count == 4)
        #expect(!focus.includes(original[2]))
    }

    @Test("Project changes separate targets, keep unassigned paths, and use the same hard-link totals as files")
    func projectChanges() async throws {
        let localBefore = [
            item("/projects/Shared/.codex/log/one", bytes: 60),
            item("/projects/Old/.codex/log/one", bytes: 10),
            item("/projects/Stable/.codex/log/one", bytes: 20),
            item("/data", bytes: 7)
        ]
        let localAfter = [
            item("/projects/Shared/.codex/log/one", bytes: 100, link: "same"),
            item("/projects/Shared/.codex/log/two", bytes: 100, link: "same"),
            item("/projects/Empty/.codex/log/name", bytes: 0),
            item("/projects/Stable/.codex/log/two", bytes: 20),
            item("/data", bytes: 6)
        ]
        let remoteBefore = item("/app/Shared/.codex/log/one", bytes: 200, target: container)
        let renamed = AITarget(id: container.id, name: "renamed", image: "fixture")
        let remoteAfter = item("/app/Shared/.codex/log/one", bytes: 150, target: renamed)
        let pin = AIPinnedScan(mode: .deep, locations: [
            location(localBefore, later: false), location([remoteBefore], target: container, later: false)
        ])
        let latest = [location(localAfter), location([remoteAfter], target: renamed)]
        let changes = try await pin.compare(with: latest, byProject: true)
        #expect(changes.beforeBytes == 297 && changes.afterBytes == 276)
        #expect(changes.rows.isEmpty && changes.projects.map(\.delta) == [-50, 40, -10, -1, 0])
        #expect(Set(changes.projects.map(\.id)).count == 5)
        #expect(changes.matchingProjects(.smaller, query: "Docker Shared renamed").map(\.target) == [renamed])
        #expect(changes.matchingProjects(.larger, query: "Mac shared").map(\.after) == [100])
        #expect(changes.matchingProjects(.missing, query: "old").map(\.before) == [10])
        #expect(changes.matchingProjects(nil, query: "unassigned").map(\.delta) == [-1])
        #expect(changes.matchingProjects(.added, query: "Empty").map(\.delta) == [0])
        #expect(changes.matchingProjects(nil, query: "Stable").isEmpty)
        let paths = try await pin.compare(with: latest)
        #expect(paths.netBytes == changes.netBytes && paths.projects.isEmpty)
        let offline = try await pin.compare(with: [latest[0]], byProject: true)
        #expect(offline.netBytes == 29 && offline.compared == 1 && offline.unavailable == [container.name])
        #expect(offline.projects.allSatisfy { $0.target == .mac })
    }

    @Test("Only a later matching location can count as empty or changed")
    func scope() async throws {
        let old = location([item("/data", bytes: 12, target: container)], target: container, later: false)
        let pin = AIPinnedScan(mode: .deep, locations: [old])
        let replacement = AITarget(id: "different-id", name: container.name, image: container.image)
        for current in [[], [location([], target: replacement)], [location([], target: container, scope: "other")]] {
            let result = try await pin.compare(with: current)
            #expect(result.rows.isEmpty && result.compared == 0 && result.unavailable == [container.name])
        }
        let same = try await pin.compare(with: [old])
        #expect(same.waiting == 1 && same.compared == 0 && same.unavailable.isEmpty)
        let empty = try await pin.compare(with: [location([], target: container)])
        #expect(empty.compared == 1 && empty.rows.map(\.change) == [.missing])
        #expect(empty.netBytes == -12)
    }

    @Test("Net totals skip offline and unrefreshed targets and saturate across locations")
    func netTotals() async throws {
        let mac = location([item("/mac", bytes: 40)], later: false)
        let remote = location([item("/data", bytes: 12, target: container)], target: container, later: false)
        let pin = AIPinnedScan(mode: .quick, locations: [mac, remote])
        let updated = location([item("/mac", bytes: 50)])
        for current in [[updated], [remote, updated]] {
            let changes = try await pin.compare(with: current)
            #expect(changes.compared == 1 && changes.beforeBytes == 40 && changes.afterBytes == 50)
            #expect(changes.netBytes == 10)
        }
        let large = location([item("/data", bytes: .max, target: container)], target: container)
        let full = try await pin.compare(with: [updated, large])
        #expect(full.compared == 2 && full.beforeBytes == 52 && full.afterBytes == Int64.max)
    }

    @Test("Renamed containers retain identity, while distinct Linux spellings stay separate")
    func distinctBytes() async throws {
        let renamed = AITarget(id: container.id, name: "new-name", image: container.image)
        let old = location([item("/caf\u{e9}", bytes: 1, target: container)], target: container, later: false)
        let pin = AIPinnedScan(mode: .deep, locations: [old])
        let latest = location([item("/cafe\u{301}", bytes: 1, target: renamed)], target: renamed)
        let results = try await pin.compare(with: [latest])
        #expect(results.compared == 1)
        #expect(Set(results.rows.map(\.change)) == [.added, .missing])
        #expect(results.matching(nil, query: "new-name").map(\.change) == [.added])
    }

    @Test("Pinning snapshots the measured scan, never persists paths or changes selections, and clears with history")
    @MainActor
    func workflow() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? fm.removeItem(at: root)
        }
        let logs = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        let first = logs.appendingPathComponent("private-fixture")
        try Data("one".utf8).write(to: first)
        let mac = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path]) { _ in
            Issue.record("Comparison must never clean files")
        }
        let workspace = AIWorkspace(mac: mac, defaults: defaults)
        workspace.preferences.includeDocker = false

        func scan(deep: Bool = false) async throws {
            workspace.start(deep: deep)
            #expect(workspace.comparisonLocations.isEmpty)
            let deadline = ContinuousClock.now + .seconds(10)
            while workspace.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(!workspace.busy)
        }

        workspace.pinScan()
        #expect(workspace.preferences.history.pinned == nil)
        try await scan()
        workspace.pinScan()
        let pin = try #require(workspace.preferences.history.pinned)
        #expect(pin.locations.count == 1 && pin.locations[0].items.count == 1)
        #expect(AIPreferences(defaults: defaults).history.pinned == nil)
        let data = try #require(defaults.data(forKey: "ai.history"))
        #expect(!String(decoding: data, as: UTF8.self).contains("private-fixture"))
        try Data("two".utf8).write(to: logs.appendingPathComponent("new"))
        try await scan(deep: true)
        #expect(try await pin.compare(with: workspace.comparisonLocations).compared == 0)
        try await scan()
        let result = try await pin.compare(with: workspace.comparisonLocations)
        #expect(result.rows.map(\.change) == [.added])
        let row = try #require(result.rows.first)
        workspace.inspect(.changes([row.id]))
        let shown = await AIResults.prepare(items: workspace.allItems, request: .init(workspace))
        #expect(shown.visibleIDs == [row.id])
        #expect(workspace.selection.isEmpty && shown.eligibleBytes == 0)
        try await scan()
        #expect(workspace.focus == nil)
        #expect(workspace.preferences.history.pinned?.id == pin.id)
        workspace.preferences.trackHistory = false
        workspace.pinScan()
        #expect(workspace.preferences.history.pinned == nil)
        #expect(workspace.comparisonLocations.isEmpty)
    }
}
