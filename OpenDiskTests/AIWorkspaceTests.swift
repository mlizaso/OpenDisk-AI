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

    @Test("Mac-only scans never launch Docker and stay complete for the chosen scope")
    func macOnly() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = AIPreferences(defaults: defaults)
        #expect(preferences.includeDocker && preferences.scanOnLaunch)
        preferences.includeDocker = false
        preferences.scanOnLaunch = false

        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(name)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("one")
        try Data("entry".utf8).write(to: log)
        try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: log.path)
        let cli = root.appendingPathComponent("synthetic-cli")
        let marker = root.appendingPathComponent("called")
        try Data("#!/bin/sh\ntouch \"${0%/*}/called\"\nexit 1\n".utf8).write(to: cli)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let mac = MacAIService(home: root.path, temporaryDirectories: [], deepRoots: [root.path]) { _ in
            Issue.record("Unexpected cleanup")
        }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: cli), defaults: defaults)
        workspace.scanOnFirstAppearance()
        #expect(!workspace.busy)
        #expect(!workspace.canRetry(.mac))
        workspace.start()
        try await wait(workspace)
        #expect(workspace.shareReport.complete)
        #expect(!workspace.discovered)
        #expect(workspace.dockerError == nil)
        #expect(workspace.dockerStatus == "Docker excluded")
        let item = try #require(workspace.allItems.first)
        workspace.select([item], enabled: true)
        #expect(!workspace.canRetry(.mac))
        workspace.retry(.mac)
        #expect(!workspace.busy)
        #expect(workspace.chosen == [item])
        #expect(workspace.selectionBytes == item.bytes)
        workspace.clear()
        #expect(workspace.selectionBytes == 0)
        workspace.preferences.includeDocker = true
        workspace.preferences.scanOnLaunch = true
        #expect(workspace.shareReport.mode == .quick)
        #expect(workspace.shareReport.dockerDiscovery == .excluded)
        workspace.scanOnFirstAppearance()
        #expect(!workspace.busy)
        #expect(workspace.canRetry(.mac))
        workspace.retry(.mac)
        try await wait(workspace)
        #expect(workspace.shareReport.complete)
        #expect(!fm.fileExists(atPath: marker.path))

        workspace.start()
        try await wait(workspace)
        #expect(fm.fileExists(atPath: marker.path))
        #expect(!workspace.shareReport.complete)
        workspace.preferences.includeDocker = false
        #expect(!workspace.shareReport.complete)
        #expect(workspace.shareReport.dockerDiscovery == .unavailable)
        workspace.start(deep: true)
        try await wait(workspace)
        #expect(workspace.shareReport.complete)
        #expect(workspace.shareReport.mode == .deep)
        #expect(workspace.shareReport.dockerDiscovery == .excluded)
        #expect(workspace.dockerStatus == "Docker excluded")
    }

    @Test("Folder-only discovery skips home, temporary locations and Docker while retaining saved preferences")
    func addedFoldersOnly() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for path in ["home/.codex/log/home", "tmp/codex/temp", "drive/team/.codex/log/one", "drive/weights.gguf"] {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("demo".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: url.path)
        }
        let cli = root.appendingPathComponent("fixture")
        let marker = root.appendingPathComponent("called")
        try Data("#!/bin/sh\ntouch \"${0%/*}/called\"\nexit 1\n".utf8).write(to: cli)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let mac = MacAIService(home: root.appendingPathComponent("home").path,
                               temporaryDirectories: [root.appendingPathComponent("tmp").path],
                               deepRoots: [root.path]) { _ in Issue.record("Unexpected cleanup") }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: cli))
        workspace.preferences.plan.status = .eligible
        workspace.scanFolders()
        #expect(!workspace.busy)
        let drive = root.appendingPathComponent("drive")
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("demo".utf8).write(to: other.appendingPathComponent("snapshot.gguf"))
        workspace.preferences.roots = [drive.path, other.path]
        workspace.preferences.includeRoot(other.path, enabled: false)
        workspace.scanFolders()
        try await wait(workspace)
        #expect(workspace.scanMode == .folders && workspace.focus == .folders)
        #expect(workspace.shareReport.mode == .folders && workspace.shareReport.dockerDiscovery == .excluded)
        #expect(workspace.shareReport.complete)
        #expect(workspace.preferences.includeDocker && !workspace.canRefreshDocker)
        #expect(workspace.preferences.plan.status == .eligible)
        #expect(Set(workspace.allItems.map(\.path)) == [drive.path + "/team/.codex/log/one", drive.path + "/weights.gguf"])
        #expect(workspace.allItems.allSatisfy { $0.protection != nil && $0.fingerprint.isEmpty })
        let shown = await AIResults.prepare(items: workspace.visibleItems, request: .init(workspace))
        #expect(shown.visibleIDs.count == 2 && shown.eligibleIDs.isEmpty)
        workspace.select(workspace.allItems, enabled: true)
        #expect(workspace.chosen.isEmpty)
        let baseline = workspace.historyKey(.mac)
        workspace.refreshDocker()
        #expect(!workspace.busy)
        try Data("new".utf8).write(to: drive.appendingPathComponent("more.safetensors"))
        workspace.retry(.mac)
        try await wait(workspace)
        #expect(!fm.fileExists(atPath: marker.path))
        #expect(workspace.allItems.count == 3 && workspace.historyKey(.mac) == baseline)
        workspace.preferences.includeRoot(drive.path, enabled: false)
        #expect(!workspace.canRetry(.mac) && !workspace.canScanFolders)
        #expect(workspace.scanRoots == [drive.path] && workspace.historyKey(.mac) == baseline)
        workspace.preferences.includeRoot(other.path, enabled: true)
        workspace.retry(.mac)
        try await wait(workspace)
        #expect(workspace.allItems.map(\.path) == [other.path + "/snapshot.gguf"])
        #expect(workspace.historyKey(.mac) != baseline)
        #expect(!fm.fileExists(atPath: marker.path))
        workspace.start()
        try await wait(workspace)
        #expect(fm.fileExists(atPath: marker.path))
        #expect(workspace.historyKey(.mac) != baseline && workspace.scanMode == .quick)
        #expect(workspace.scanRoots == [other.path])
        #expect(!workspace.allItems.contains { $0.path.hasPrefix(drive.path + "/") })
        #expect(workspace.focus == nil)
        let local = try #require(workspace.allItems.first { $0.path.hasSuffix("/log/home") })
        workspace.select([local], enabled: true)
        workspace.scanFolders()
        #expect(!workspace.busy && workspace.chosen == [local])
    }

    @Test("A Mac-only retry can complete a stopped pass, but cannot replace cancelled Docker discovery")
    func retryAfterStop() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for includeDocker in [true, false] {
            let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
            let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: root.appendingPathComponent("missing")))
            workspace.preferences.includeDocker = includeDocker
            workspace.start()
            workspace.stop()
            try await wait(workspace)
            try #require(workspace.cancelled)
            workspace.retry(.mac)
            try await wait(workspace)
            #expect(workspace.cancelled == includeDocker)
            #expect((workspace.lastScan == nil) == includeDocker)
            #expect(workspace.shareReport.complete == !includeDocker)
            #expect(workspace.shareReport.dockerDiscovery == (includeDocker ? .notChecked : .excluded))
            #expect(workspace.preferences.history.samples.count == (includeDocker ? 0 : 1))
        }
    }

    @Test("Refreshing Docker can discover and retire containers without rereading Mac files or dropping Mac choices")
    func refreshDocker() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("one")
        try Data("log".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: file.path)
        let cli = root.appendingPathComponent("synthetic-cli")
        let list = root.appendingPathComponent("targets")
        let id = String(repeating: "f", count: 64)
        let target = AITarget(id: id, name: "studio", image: "demo")
        try Data("""
        #!/bin/sh
        case "$1:$3" in
            context:*) echo unix:///fixture.sock ;;
            --host:ps) cat "${0%/*}/targets" ;;
            --host:inspect) echo "$@" >> "${0%/*}/inspected"; echo '""' ;;
            --host:exec) printf '0\\0001\\000/root/.codex/sessions/one.jsonl\\0001 2 81a4 1 8 5 1600000000 1600000000\\n\\000end\\000' ;;
            *) exit 1 ;;
        esac
        """.utf8).write(to: cli)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: cli))
        #expect(!workspace.canRefreshDocker)
        workspace.preferences.includeDocker = false
        workspace.start()
        try await wait(workspace)
        let local = try #require(workspace.allItems.first)
        workspace.select([local], enabled: true)
        #expect(!workspace.canRefreshDocker)
        workspace.preferences.includeDocker = true
        let date = workspace.checkedAt[.mac]
        let checked = workspace.lastScan
        try Data("new file".utf8).write(to: folder.appendingPathComponent("two"))
        try Data("[\"\(id)\",\"studio\",\"demo\"]\n".utf8).write(to: list)
        workspace.refreshDocker()
        try await wait(workspace)
        #expect(workspace.targets == [.mac, target])
        #expect(workspace.checkedAt[.mac] == date)
        #expect(workspace.lastScan == checked)
        #expect(workspace.checkedDockerAt != nil)
        #expect(workspace.reports[.mac]?.items == [local])
        #expect(workspace.chosen == [local])
        #expect(workspace.shareReport.complete)
        #expect(workspace.preferences.history.samples.count == 2)
        let dockerDate = try #require(workspace.checkedDockerAt)
        workspace.refreshDocker()
        workspace.stop()
        try await wait(workspace)
        try #require(workspace.cancelled)
        workspace.refreshDocker()
        try await wait(workspace)
        #expect(!workspace.cancelled)
        #expect(workspace.checkedAt[.mac] == date && workspace.lastScan == checked)
        let refreshedDate = try #require(workspace.checkedDockerAt)
        #expect(refreshedDate > dockerDate)
        #expect(workspace.preferences.history.samples.count == 3)
        workspace.scope = .target(target)
        let remote = try #require(workspace.visibleItems.first)
        workspace.select([remote], enabled: true)
        #expect(!workspace.canRefreshDocker)
        workspace.pauseContainer(target)
        #expect(workspace.skippedContainers.isEmpty)
        #expect(!workspace.canPauseContainer(.mac))
        workspace.refreshDocker()
        #expect(!workspace.busy && workspace.selection.count == 2)
        workspace.select([remote], enabled: false)
        workspace.pauseContainer(target)
        #expect(workspace.scope == .containers && workspace.skippedContainers == [target])
        #expect(workspace.targets == [.mac] && !workspace.canRetry(target))
        #expect(workspace.checkedAt[target] == nil && workspace.reports[target] == nil)
        workspace.select([remote], enabled: true)
        #expect(workspace.chosen == [local])

        // Refresh lists skipped containers without inspecting or entering them.
        let access = root.appendingPathComponent("inspected")
        try Data().write(to: access)
        let renamed = AITarget(id: id, name: "renamed", image: "demo")
        let next = AITarget(id: String(repeating: "2", count: 64), name: target.name, image: "demo")
        let firstRow = "[\"\(id)\",\"renamed\",\"demo\"]\n"
        let secondRow = "[\"\(next.id)\",\"studio\",\"demo\"]\n"
        try Data(firstRow.utf8).write(to: list)
        workspace.refreshDocker()
        try await wait(workspace)
        #expect(try Data(contentsOf: access).isEmpty)
        #expect(workspace.skippedContainers == [renamed] && workspace.targets == [.mac])
        #expect(workspace.dockerStatus == "0 included · 1 skipped")
        #expect(workspace.shareReport.complete && workspace.shareReport.skippedContainers == 1)
        let export = String(decoding: try JSONEncoder().encode(workspace.shareReport), as: UTF8.self)
        #expect(!export.contains(id) && !export.contains("renamed") && !export.contains("demo"))
        try Data((firstRow + secondRow).utf8).write(to: list)
        workspace.refreshDocker()
        try await wait(workspace)
        let inspected = try String(contentsOf: access, encoding: .utf8)
        #expect(inspected.contains(next.id) && !inspected.contains(id))
        #expect(workspace.targets == [.mac, next] && workspace.skippedContainers == [renamed])
        #expect(workspace.reports[next]?.items.count == 1)
        workspace.preferences.resume(renamed)
        #expect(workspace.shareReport.skippedContainers == 1)
        workspace.refreshDocker()
        try await wait(workspace)
        #expect(workspace.skippedContainers.isEmpty && workspace.shareReport.skippedContainers == 0)
        #expect(workspace.targets == [.mac, renamed, next])
        #expect(workspace.reports[renamed]?.items.count == 1)
        #expect(workspace.chosen == [local])
        try Data().write(to: list)
        workspace.refreshDocker()
        try await wait(workspace)
        #expect(workspace.scope == .containers && workspace.visibleCount == 0)
        #expect(workspace.shareReport.dockerDiscovery == .listed)
        #expect(workspace.shareReport.complete)
        #expect(workspace.targets == [.mac])
        #expect(workspace.reports[target] == nil && workspace.checkedAt[target] == nil)
        workspace.select([remote], enabled: true)
        #expect(workspace.chosen == [local])
        try fm.removeItem(at: list)
        workspace.refreshDocker()
        try await wait(workspace)
        #expect(workspace.dockerError != nil)
        #expect(!workspace.shareReport.complete)
        #expect(workspace.chosen == [local])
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

    @Test("Chart snapshots belong to one inventory even when filtering finishes in a different order")
    func chartSource() {
        let all = AIStorageChart.Source(revision: 4, scope: .all)
        let docker = AIStorageChart.Source(revision: 4, scope: .containers)
        let next = AIStorageChart.Source(revision: 5, scope: .all)
        let item = AIItem(target: .mac, tool: "Codex", kind: .logs, path: "/one", bytes: 8,
                          modified: .distantPast, fingerprint: "fixture", protection: nil)
        let old = AIStorageChart.Snapshot(source: all, items: [item])
        let switched = AIStorageChart.Snapshot(source: docker, items: [])
        #expect(old.source != docker && switched.source != all)
        #expect(old.source != next)
        #expect(old.total == 8 && switched.total == 0)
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
        let failedIDs = workspace.receiptMatches(workspace.receipts).unfinished
        #expect(failedIDs == Set(workspace.receipts.filter { $0.failure != nil }.map(\.item.id)))
        #expect(failedIDs.count == 1)
        #expect(workspace.receiptMatches(workspace.receipts).listedAgain.isEmpty)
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

    @Test("Visible bulk operations preserve hidden choices, protections, scan boundaries and selection review")
    func bulkMenu() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for path in [".codex/log/a", ".codex/log/recent", ".codex/log/kept", ".codex/cache/b", ".claude/debug/c"] {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("entry".utf8).write(to: url)
            if !path.hasSuffix("/recent") {
                try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: url.path)
            }
        }
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let workspace = AIWorkspace(mac: mac)
        workspace.preferences.includeDocker = false
        workspace.start()
        try await wait(workspace)
        let kept = try #require(workspace.allItems.first { $0.path.hasSuffix("/kept") })
        let hidden = try #require(workspace.allItems.first { $0.tool == "Claude Code" })
        workspace.select([hidden], enabled: true)
        workspace.search = "Codex"
        let old = await AIResults.prepare(items: workspace.visibleItems, request: .init(workspace))
        workspace.updateKeep { _ = $0.locations.insert(.init(kept)) }
        workspace.selectVisible(old, enabled: true)
        #expect(workspace.chosen == [hidden])
        let result = await AIResults.prepare(items: workspace.visibleItems, request: .init(workspace))
        #expect(result.groups.count == 2 && result.eligibleIDs.count == 2)
        let logs = try #require(result.groups.first { $0.id.kind == .logs }?.id)
        workspace.selectVisible(result, group: logs, enabled: true)
        #expect(workspace.selection.count == 2 && workspace.selection[kept.id] == nil)
        workspace.search = "another tool"
        workspace.selectVisible(result, group: logs, enabled: false)
        #expect(workspace.selection.count == 2)
        workspace.search = "Codex"
        workspace.selectVisible(result, group: logs, enabled: false)
        #expect(workspace.chosen == [hidden])
        workspace.selectVisible(result, enabled: true)
        #expect(workspace.selection.count == 3 && workspace.selection[kept.id] == nil)
        #expect(workspace.selectionBytes == result.eligibleBytes + hidden.bytes)
        workspace.selectVisible(result, enabled: false)
        #expect(workspace.chosen == [hidden])
        workspace.start()
        try await wait(workspace)
        workspace.selectVisible(result, enabled: true)
        #expect(workspace.selection.isEmpty && workspace.receipts.isEmpty)
    }

    @Test("Recent activity expiring while a menu is open invalidates the group and footer actions")
    func expiredGroup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let log = root.appendingPathComponent(".codex/log/entry")
        try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("entry".utf8).write(to: log)
        let now = Date.now
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-25 * 3600)], ofItemAtPath: log.path)
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let workspace = AIWorkspace(mac: mac)
        workspace.preferences.includeDocker = false
        workspace.preferences.plan = AIPlan(profile: .recent, recentPeriod: .day)
        workspace.start()
        try await wait(workspace)
        let result = await AIResults.prepare(items: workspace.visibleItems, request: .init(workspace),
                                             now: now.addingTimeInterval(-2 * 3600))
        let group = try #require(result.groups.first?.id)
        #expect(result.eligible[group]?.count == 1 && result.eligibleIDs.count == 1)
        let expires = try #require(result.nextRefresh)
        #expect(expires < now)
        workspace.selectVisible(result, group: group, enabled: true)
        workspace.selectVisible(result, enabled: true)
        #expect(workspace.selection.isEmpty)
    }

    @Test("A completed path recreated by a writer is visible after cleanup with no automatic selection")
    func recreatedPath() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("active-log")
        try Data("archived".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: file.path)
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { path in
            try FileManager.default.moveItem(at: path, to: root.appendingPathComponent("moved"))
            try Data("fresh".utf8).write(to: path)
        }
        let workspace = AIWorkspace(mac: mac)
        workspace.preferences.includeDocker = false
        workspace.start()
        try await wait(workspace)
        let old = try #require(workspace.allItems.first)
        workspace.select([old], enabled: true)
        workspace.clean(workspace.chosen)
        try await wait(workspace)
        #expect(workspace.receipts.map(\.outcome) == [.completed])
        let matches = workspace.receiptMatches(workspace.receipts)
        #expect(matches.unfinished.isEmpty && matches.listedAgain == [old.id])
        workspace.inspect(.listedAgain(matches.listedAgain))
        let results = await AIResults.prepare(items: workspace.visibleItems, request: .init(workspace))
        #expect(results.visibleIDs == [old.id] && results.eligibleIDs.isEmpty)
        #expect(workspace.selection.isEmpty && workspace.allItems.first != old)
        #expect(try String(contentsOf: file, encoding: .utf8) == "fresh")
        workspace.retry(.mac)
        try await wait(workspace)
        #expect(workspace.focus == nil && workspace.selection.isEmpty)
    }

    @Test("A review search can exclude visible matches without dropping hidden selections or reordering the snapshot")
    func reviewSearch() {
        let container = AITarget(id: "98bfedcb", name: "training", image: "lab/demo:2")
        func item(_ target: AITarget, _ path: String) -> AIItem {
            AIItem(target: target, tool: "Codex", kind: .logs, path: path,
                   bytes: 10, modified: .distantPast, fingerprint: "demo", protection: nil)
        }
        let local = item(.mac, "/logs/build")
        let remote = item(container, "/logs/build")
        let omitted = item(container, "/logs/other")
        let original = [remote, local, omitted]
        var review = AIReview(original: original, excluded: [omitted.id])
        for query in [" TRAINING ", "98bf", "demo:2"] {
            let matches = review.matches(query)
            #expect(review.selected == [remote, local])
            #expect(matches.hiddenSelected == 1)
            #expect(matches.shown == [remote, omitted])
            #expect(matches.shownSelectedIDs == [remote.id])
            #expect(review.totals.bytes == 20)
        }
        review.include(false, ids: review.matches("training").shownSelectedIDs)
        #expect(review.selected == [local])
        #expect(review.matches("").hiddenSelected == 0)
        #expect(review.totals.dockerCount == 0 && review.totals.bytes == 10)
        review.include(true, ids: [remote.id])
        let visible = review.matches("training")
        review.include(false, ids: Set(review.selected.map(\.id)).subtracting(visible.shownSelectedIDs))
        #expect(review.selected == [remote])
        #expect(review.matches("training").hiddenSelected == 0)
        let summary = AIReceipt.Summary([
            AIReceipt(item: remote, outcome: .failed("changed")),
            AIReceipt(item: local, outcome: .completed),
            AIReceipt(item: omitted, outcome: .skipped)
        ])
        #expect(summary.completed.localCount == 1 && summary.completed.localBytes == local.bytes)
        #expect(summary.completed.dockerCount == 0)
        #expect(summary.failures == 1 && summary.skipped == 1)
    }

    @Test("Review can keep a whole category across locations without undoing other exclusions")
    func excludeCategory() {
        let remote = AITarget(id: "remote", name: "lab", image: "demo")
        func row(_ name: String, _ kind: AIKind, _ target: AITarget = .mac) -> AIItem {
            AIItem(target: target, tool: "Codex", kind: kind, path: "/" + name, bytes: 4096,
                   modified: .distantPast, fingerprint: name, protection: nil)
        }
        let ignored = row("already-kept", .scratch)
        let logs = row("log", .logs)
        let generated = row("image", .generated, remote)
        let original = [ignored, row("history", .sessions), logs, row("history", .sessions, remote), generated]
        var review = AIReview(original: original, excluded: [ignored.id])
        #expect(review.matches("Mac").hiddenSelected == 2)
        #expect(review.counts == [.sessions: 2, .logs: 1, .generated: 1])
        review.exclude(.sessions)
        #expect(review.selected == [logs, generated])
        #expect(review.matches("Mac").hiddenSelected == 1 && review.totals.bytes == 8192)
        review.exclude(.generated)
        #expect(review.totals.dockerCount == 0 && review.kinds == [.logs])
        #expect(review.matches("Mac").hiddenSelected == 0 && review.selected == [logs])
        review.exclude(.logs)
        #expect(review.selected.isEmpty && review.original == original)
        review.include(true, ids: [logs.id])
        #expect(review.selected == [logs] && review.excluded.contains(ignored.id))
    }

    @Test("Stopping cleanup lets an in-flight move finish, skips later items and refreshes the inventory")
    func stopCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent(".codex/log")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["first", "second", "third"] {
            let url = folder.appendingPathComponent(name)
            try Data("log".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: url.path)
        }
        let moved = root.appendingPathComponent("moved")
        let gate = DispatchSemaphore(value: 0)
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { file in
            try FileManager.default.moveItem(at: file, to: moved)
            // Keep the first operation in flight while the user requests a stop.
            if gate.wait(timeout: .now() + 5) == .timedOut { Issue.record("Stop was not received") }
        }
        let workspace = AIWorkspace(mac: mac)
        workspace.preferences.includeDocker = false
        workspace.start()
        try await wait(workspace)
        workspace.select(workspace.allItems, enabled: true)
        let snapshot = workspace.chosen
        try #require(snapshot.count == 3)
        workspace.clean(snapshot)
        let deadline = ContinuousClock.now + .seconds(4)
        while !fm.fileExists(atPath: moved.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        workspace.stopCleanup()
        #expect(workspace.stoppingCleanup)
        gate.signal()
        try await wait(workspace)
        #expect(!workspace.stoppingCleanup)
        #expect(!workspace.cancelled)
        #expect(workspace.receipts.map(\.outcome) == [.completed, .skipped, .skipped])
        #expect(workspace.receipts.map(\.item) == snapshot)
        #expect(Set(workspace.allItems.map(\.id)) == Set(snapshot.dropFirst().map(\.id)))
        #expect(workspace.selection.isEmpty)
        let remaining = workspace.receiptMatches(Array(workspace.receipts.suffix(1))).unfinished
        #expect(remaining == [snapshot[2].id])
        workspace.inspect(.unfinished(remaining))
        let current = await AIResults.prepare(items: workspace.allItems, request: .init(workspace))
        #expect(current.visibleIDs == remaining)
        #expect(workspace.selection.isEmpty && !workspace.busy)
        workspace.select(workspace.allItems, enabled: true)
        workspace.clean(workspace.chosen)
        #expect(workspace.focus == nil)
        workspace.stopCleanup()
        try await wait(workspace)
        #expect(workspace.receipts.map(\.outcome) == [.skipped, .skipped])
        #expect(workspace.allItems.count == 2)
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

    @Test("Unreadable keeps block selection and inspection until explicit recovery")
    func recoverUnreadableRules() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = Data(#"{"projects":["Example"],"locations":"unsupported"}"#.utf8)
        defaults.set(saved, forKey: "ai.keep")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let logs = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        for name in ["alpha", "beta"] {
            let file = logs.appendingPathComponent(name)
            try Data("sample".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: file.path)
        }
        let mac = MacAIService(home: root.path, temporaryDirectories: []) { _ in Issue.record("Unexpected cleanup") }
        let workspace = AIWorkspace(mac: mac, docker: DockerAIService(executable: root.appendingPathComponent("absent")),
                                    defaults: defaults)
        workspace.start()
        try await wait(workspace)
        let items = workspace.allItems
        try #require(items.count == 2 && items.allSatisfy { $0.blockedReason == nil })
        #expect(workspace.preferences.keep.isUnreadable)
        let result = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(result.eligibleBytes == 0)
        let copies = try await AIDuplicates.verify(items, keep: workspace.preferences.keep)
        #expect(copies.checked == 0 && copies.skipped == 2)
        workspace.select(items, enabled: true)
        #expect(workspace.chosen.isEmpty)
        workspace.updateKeep { _ = $0.projects.insert("Another") }
        #expect(defaults.data(forKey: "ai.keep") == saved)
        workspace.resetUnreadableKeepRules()
        #expect(!AIPreferences(defaults: defaults).keep.isUnreadable)
        #expect(workspace.chosen.isEmpty)
        workspace.select(items, enabled: true)
        #expect(workspace.chosen.count == 2)
        workspace.keepMacLocations([logs, logs])
        #expect(workspace.chosen.isEmpty)
        #expect(workspace.preferences.keep.locations.count == 1)
        workspace.resetUnreadableKeepRules()
        #expect(AIPreferences(defaults: defaults).keep.protects(items[0]))
        #expect(try fm.contentsOfDirectory(atPath: logs.path).count == 2)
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
