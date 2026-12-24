import Foundation
import Testing
@testable import OpenDisk

@Suite("Inventory scale", .serialized)
struct AIInventoryScaleTests {
    // The normal suite uses the same layouts at small scale. The optional
    // release run measures complete passes without timing-based assertions.
    private let large = ProcessInfo.processInfo.environment["OPENDISK_SCALE"] == "1"

    @Test("Overlapping project roots yield one copy of each artifact, with repository metadata untouched")
    func overlappingRoots() async throws {
        let count = large ? 1_024 : 8
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("home")
        let projects = root.appendingPathComponent("projects")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        var expected = Set<String>()
        var extra = [projects.path]
        for index in 0..<count {
            let project = projects.appendingPathComponent("workspace-\(index)")
            if index.isMultiple(of: 4) { extra.append(project.path) }
            for name in ["AGENTS.md", ".codex/log/run", ".claude/projects/name/session.jsonl",
                         ".aider.chat.history.md", ".git/old/.codex/log/ignored"] {
                let file = project.appendingPathComponent(name)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("fixture".utf8).write(to: file)
                if !name.hasPrefix(".git/") && name != "AGENTS.md" { expected.insert(file.path) }
            }
        }
        let mac = MacAIService(home: home.path, temporaryDirectories: [], deepRoots: [root.path]) { _ in
            Issue.record("Discovery attempted cleanup")
        }
        for deep in [false, true] {
            let start = ContinuousClock.now
            let report = await mac.scan(deep: deep, additionalRoots: extra.reversed())
            if large { print("Inventory scale · deep \(deep) · \(report.items.count) items · \(start.duration(to: .now))") }
            #expect(report.warnings.isEmpty)
            #expect(report.items.count == expected.count)
            #expect(Set(report.items.map(\.path)) == expected)
            #expect(report.items.allSatisfy { $0.protection != nil })
            #expect(report.coverage.contains { $0.state == .excluded })
        }
    }

    @Test("Wide transcript directories preserve nested recovery data and match a relocated read-only scan")
    func wideSessions() async throws {
        let count = large ? 20_000 : 20
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let store = root.appendingPathComponent(".codex")
        let sessions = store.appendingPathComponent("sessions/2026/12/24")
        let recovery = sessions.appendingPathComponent(".codex/db-backups")
        let other = root.appendingPathComponent("other")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: recovery, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let saved = recovery.appendingPathComponent("archive.jsonl")
        try Data("archive".utf8).write(to: saved)
        for index in 0..<count {
            try Data().write(to: sessions.appendingPathComponent("rollout-\(index).jsonl"))
        }
        var expected = Set<String>()
        for relocated in [false, true] {
            let mac = MacAIService(home: relocated ? other.path : root.path, temporaryDirectories: [],
                                   environment: relocated ? ["CODEX_HOME": store.path] : [:]) { _ in
                Issue.record("Discovery attempted cleanup")
            }
            let start = ContinuousClock.now
            let report = await mac.scan()
            if large { print("Inventory scale · relocated \(relocated) · \(count) transcripts · \(start.duration(to: .now))") }
            #expect(report.items.count == count + 1)
            let archive = try #require(report.items.first { $0.path == saved.path })
            #expect(archive.protection != nil)
            let ids = Set(report.items.map(\.id))
            if relocated {
                #expect(ids == expected)
                #expect(report.items.allSatisfy { $0.protection != nil })
            } else {
                expected = ids
                #expect(report.items.filter { $0.protection == nil }.count == count)
            }
        }
        let wide = try MacAIService.Entry.read(sessions.path)
        let limit = large ? 128 : 8
        let start = ContinuousClock.now
        do {
            _ = try wide.children(limit: limit)
            Issue.record("The bounded reader accepted the entire directory")
        } catch POSIXError.EFBIG {
            if large { print("Inventory scale · bounded \(limit) of \(count) siblings · \(start.duration(to: .now))") }
        }
    }

    @Test("Model search preserves distinct shards and counts hard-linked storage only once")
    func modelShards() async {
        let count = large ? 20_000 : 100
        let items = (0..<count).map { index in
            AIItem(target: .mac, tool: AIRule.standaloneModelTool, kind: .models,
                   path: "/data/version-\(index % 10)/part-\(index).safetensors",
                   bytes: 4096, modified: .now, fingerprint: "", protection: "Filename only",
                   linkedBytes: ["paired-\(index / 2)": 4096])
        }
        let start = ContinuousClock.now
        let inventory = AIModelInventory(await AIModelService.inspect(items))
        let filtered = inventory.matches(.standalone, query: "version-6/")
        if large { print("Inventory scale · model filter · \(count) shards · \(start.duration(to: .now))") }
        #expect(inventory.totalBytes == Int64(count / 2) * 4096)
        #expect(filtered.count == count / 10)
        #expect(filtered.allSatisfy { $0.item.path.contains("version-6/") && $0.warning == nil })
    }

    @Test("Large file comparisons retain path identity and distinguish renamed paths from stable siblings")
    func compareInventory() async throws {
        let count = large ? 50_000 : 200
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        func logs(start: Int) -> [AIItem] {
            (start..<(start + count)).map { index in
                AIItem(target: .mac, tool: "Codex", kind: .logs, path: "/demo/\(index)",
                       bytes: 4096, modified: date, fingerprint: "", protection: "Fixture")
            }
        }
        let old = AIPinnedScan.Location(target: .mac, scope: "logs", checked: date, items: logs(start: 0))
        let new = AIPinnedScan.Location(target: .mac, scope: "logs", checked: date.addingTimeInterval(60),
                                        items: logs(start: count / 2))
        let pin = AIPinnedScan(mode: .quick, locations: [old])
        let start = ContinuousClock.now
        let comparison = try await pin.compare(with: [new])
        let filtered = comparison.matching(.added, query: "Mac Codex logs demo")
        if large { print("Inventory scale · compare and search · \(count) paths · \(start.duration(to: .now))") }
        #expect(comparison.rows.count == count && filtered.count == count / 2)
        #expect(Set(comparison.rows.map(\.id)).count == count)
        #expect(filtered.allSatisfy { $0.current && $0.delta == 4096 })
        let projectStart = ContinuousClock.now
        let projects = try await pin.compare(with: [new], byProject: true)
        if large { print("Inventory scale · project comparison · \(count) paths · \(projectStart.duration(to: .now))") }
        #expect(projects.netBytes == comparison.netBytes && projects.projects.isEmpty)
    }

    @Test("Many histories keep stable IDs and byte totals across search, sort, protection and review")
    @MainActor
    func manyRows() async {
        let count = large ? 50_000 : 200
        let workspace = AIWorkspace()
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        let items = (0..<count).map { index in
            AIItem(target: .mac, tool: "Codex", kind: .sessions, path: "/history/team-\(index % 100)/session-\(index).jsonl",
                   bytes: 4096, modified: date.addingTimeInterval(Double(index)), fingerprint: "\(index)", protection: nil)
        }
        workspace.updateKeep { rules in
            for index in stride(from: 0, to: count, by: 5) { rules.locations.insert(.init(items[index])) }
        }
        let total = Int64(count) * 4096
        for order in AIResultSort.allCases {
            workspace.preferences.sort = order
            let start = ContinuousClock.now
            let result = await AIResults.prepare(items: items, request: .init(workspace))
            if large { print("Inventory scale · \(order.rawValue) · \(count) rows · \(start.duration(to: .now))") }
            #expect(result.visibleIDs.count == count)
            #expect(result.eligibleBytes == total * 4 / 5)
            #expect(result.eligibleIDs.count == count * 4 / 5)
            #expect(result.groups.count == 1 && result.groups.first?.bytes == total)
        }
        workspace.search = "/team-10/"
        let start = ContinuousClock.now
        let narrowed = await AIResults.prepare(items: items, request: .init(workspace))
        let review = AIReview(original: items)
        let matches = review.matches(workspace.search)
        if large { print("Inventory scale · results and review search · \(count) rows · \(start.duration(to: .now))") }
        #expect(narrowed.visibleIDs.count == count / 100)
        #expect(narrowed.visibleIDs == matches.shownSelectedIDs)
        #expect(narrowed.eligibleBytes == 0)
        #expect(matches.hiddenSelected == count - count / 100)
        #expect(review.totals.bytes == total)
        #expect(workspace.selection.isEmpty)
    }
}
