import CryptoKit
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
                            tool: "Codex", status: .eligible)
        let filtered = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(filtered.visibleIDs == [items[0].id])
        prefs.plan.megabytes = 5
        #expect(!items.contains { prefs.plan.matches($0) })
        #expect(workspace.chosen.isEmpty)
    }

    @Test("Size, date and natural-name ordering apply to both groups and rows without changing eligibility")
    @MainActor
    func resultOrdering() async throws {
        let workspace = AIWorkspace()
        let older = sample("/c/log10", kind: .logs, bytes: 10, days: 90)
        let newer = sample("/d/log2", kind: .logs, bytes: 15, days: 12)
        let recent = sample("/b/fixture", kind: .scratch, bytes: 5, days: 2)
        let large = sample("/a/checkpoint", kind: .models, bytes: 500, days: 60, protection: "Read only")
        let items = [newer, recent, older, large]
        let orders: [(AIResultSort, [AIItem])] = [
            (.largest, [large, newer, older, recent]),
            (.oldest, [older, newer, large, recent]),
            (.newest, [recent, newer, older, large]),
            (.name, [recent, large, newer, older])
        ]
        for (order, expected) in orders {
            workspace.preferences.sort = order
            let results = await AIResults.prepare(items: items, request: .init(workspace))
            #expect(results.groups.flatMap(\.items).map(\.id) == expected.map(\.id), "Sort by \(order.rawValue)")
            #expect(results.eligibleBytes == 30)
            #expect(results.visibleIDs == Set(items.map(\.id)))
        }
        let same = sample("/c/log10", target: docker, kind: .logs, bytes: 10, days: 90)
        let cases = [older, same, sample("/d/log10", kind: .logs, bytes: 10, days: 90)]
        for order in AIResultSort.allCases {
            let original = AIGroup.make(from: cases, query: "", kind: nil, sort: order)
            let reversed = AIGroup.make(from: cases.reversed(), query: "", kind: nil, sort: order)
            #expect(original.flatMap(\.items) == reversed.flatMap(\.items))
        }
    }

    @Test("Hidden rows become eligible precisely at the hour or the selected age threshold")
    @MainActor
    func eligibilityBoundaries() async {
        let workspace = AIWorkspace()
        let recent = sample("/recent", kind: .logs, days: 0)
        let protected = sample("/kept", kind: .logs, days: 0, protection: "Protected")
        let items = [recent, protected]
        let before = recent.modified.addingTimeInterval(3_599)
        let all = AIResults.Request(workspace)
        let locked = await AIResults.prepare(items: items, request: all, now: before)
        #expect(locked.visibleIDs.count == 2)
        #expect(locked.eligibleBytes == 0)
        #expect(locked.nextRefresh == recent.ageEligibleAt)

        workspace.preferences.plan.status = .eligible
        let eligibleOnly = AIResults.Request(workspace)
        let hidden = await AIResults.prepare(items: items, request: eligibleOnly, now: before)
        #expect(hidden.visibleIDs.isEmpty && hidden.nextRefresh == recent.ageEligibleAt)
        let ready = await AIResults.prepare(items: items, request: eligibleOnly, now: recent.ageEligibleAt)
        #expect(ready.visibleIDs == [recent.id])
        #expect(ready.eligibleBytes == recent.bytes && ready.nextRefresh == nil)

        for (profile, days) in [(AIPlan.Profile.balanced, 7), (.custom, 2), (.conservative, 30)] {
            workspace.preferences.plan = AIPlan(profile: profile, days: 2, status: .eligible)
            let request = AIResults.Request(workspace)
            #expect(request != eligibleOnly)
            #expect(request != AIResults.Request(workspace, wakeRevision: 1))
            let date = recent.modified.addingTimeInterval(Double(days) * 86_400)
            let pending = await AIResults.prepare(items: items, request: request, now: before)
            #expect(pending.nextRefresh == date && pending.visibleIDs.isEmpty)
            let afterWake = await AIResults.prepare(items: items, request: request, now: date)
            #expect(afterWake.visibleIDs == [recent.id])
        }
    }

    @Test("Search reuses source matches without carrying a project hint or container match to another row")
    func sourceSearch() {
        let first = sample("/projects/Alpha/.codex/log/one", kind: .logs)
        var second = sample("/logs/two", kind: .logs)
        second.project = "External Project"
        let third = sample("/logs/three", target: docker, kind: .logs)
        let fourth = sample("/cache/one", kind: .caches)
        let rows = [first, second, third, fourth]
        let expected: [(String, [AIItem])] = [
            ("  ALPHA ", [first]), ("external project", [second]), ("LOGS", [first, second, third]),
            ("Private-Image", [third]), ("Caches", [fourth]), ("Codex", rows),
            ("This Mac", [first, second, fourth]), ("  ", rows)
        ]
        for (term, matches) in expected {
            var search = AIItemSearch(term)
            #expect(rows.filter { search.matches($0) } == matches)
        }
    }

    @Test("Multiple words can match a single source and path without broadening quoted or pasted paths")
    func multipleTerms() {
        let local = sample("/root/a b/demo", kind: .logs)
        let remote = sample(local.path, target: docker, kind: .logs)
        let similar = sample("/root/a backup/b/demo", target: docker, kind: .logs)
        var annotated = sample("/different", target: docker, kind: .caches)
        annotated.project = "research"
        let rows = [local, remote, similar, annotated]
        for (term, expected) in [
            (" docker   codeX  DEMO ", [remote, similar]), ("research caches private-image", [annotated]),
            ("This Mac logs demo", [local]), ("\"a b/demo\"", [local, remote]),
            ("\"demo logs\"", []), ("/root/a b/demo", [local, remote]), ("demo research", [])
        ] {
            var search = AIItemSearch(term)
            #expect(rows.filter { search.matches($0) } == expected)
        }
        let matches = AIReview(original: rows).matches("demo Docker")
        #expect(matches.shown == [remote, similar])
        #expect(matches.hiddenSelected == 2)
    }

    @Test("Pasted paths preserve trailing spaces, ignore image names and recognize Mac aliases only on Mac")
    func pastedPaths() {
        let remote = AITarget(id: "id", name: "test", image: "registry/other/tool:1")
        let local = sample("/tmp/demo ")
        let similar = sample("/tmp/demo")
        let container = sample("/tmp/demo ", target: remote)
        let rows = [local, similar, container]
        for (term, expected) in [
            ("/tmp/demo \n", [local, container]), ("/private/tmp/demo ", [local]),
            ("\"/private/tmp/demo \"", [local]), ("\"/other/tool\"", []),
            ("/other/tool", []), ("registry/other/tool", [container])
        ] {
            var search = AIItemSearch(term)
            #expect(rows.filter { search.matches($0) } == expected)
        }
        let review = AIReview(original: rows).matches("/private/tmp/demo ")
        #expect(review.shownSelectedIDs == [local.id] && review.hiddenSelected == 2)
    }

    @Test("Home-relative paths match only the Mac home, including quoted folders and trailing spaces")
    func homeRelativePaths() {
        let local = sample(UserHome.path + "/Work folder/log ")
        let similar = sample(UserHome.path + "/Work folder/log")
        let backup = sample("/backup" + local.path)
        let remote = sample(local.path, target: docker)
        let rows = [local, similar, backup, remote]
        for term in ["~/Work folder/log \n", "\"~/Work folder/log \""] {
            var search = AIItemSearch(term)
            #expect(rows.filter { search.matches($0) } == [local])
            #expect(AIReview(original: rows).matches(term).hiddenSelected == 3)
        }
        var folder = AIItemSearch("~/Work folder/")
        #expect(rows.filter { folder.matches($0) } == [local, similar])
    }

    @Test("Project search and inspection keep a source tied to its project, target and category")
    @MainActor
    func projectSources() async throws {
        let local = sample("/code/alpha/.codex/log/abc", kind: .logs)
        let remote = sample(local.path, target: docker, kind: .logs)
        let cache = sample("/code/alpha/.codex/cache/file", target: docker, kind: .caches)
        let other = sample("/code/beta/.codex/log/abc", target: docker, kind: .logs)
        let projects = AIProject.make(from: [other, local, remote, cache])
        var search = AIItemSearch("Docker logs alpha")
        let filtered = projects.filter { search.matches($0) }
        #expect(filtered.map(\.id) == ["alpha"])
        var differentGroups = AIItemSearch("This Mac caches")
        #expect(!projects.contains { differentGroups.matches($0) })
        let group = try #require(filtered.first?.groups.first { $0.id.target == docker && $0.id.kind == .logs })
        let workspace = AIWorkspace()
        workspace.inspect(.projectSource("alpha", group.id), in: .target(docker))
        let result = await AIResults.prepare(items: [other, local, remote, cache], request: .init(workspace))
        #expect(result.visibleIDs == [remote.id])
        #expect(workspace.selection.isEmpty)
        workspace.scope = .all
        #expect(workspace.focus == nil)
    }

    @Test("Status filters separate saved keeps from temporary and permanent protections")
    @MainActor
    func statuses() async throws {
        let workspace = AIWorkspace()
        let kept = sample("/manual")
        let temporary = sample("/active", days: 0)
        let readOnly = sample("/model", protection: "Model")
        let ready = sample("/old")
        workspace.updateKeep { _ = $0.locations.insert(.init(kept)) }
        let rows = [kept, temporary, readOnly, ready]
        for (status, expected) in [(AIPlan.Status.eligible, [ready]), (.protected, [kept, temporary, readOnly]),
                                   (.kept, [kept]), (.all, rows)] {
            workspace.preferences.plan.status = status
            let result = await AIResults.prepare(items: rows, request: .init(workspace), now: temporary.modified)
            #expect(result.visibleIDs == Set(expected.map(\.id)))
            #expect(result.eligibleBytes == (expected.contains(ready) ? ready.bytes : 0))
        }
        workspace.preferences.plan.status = .protected
        let later = await AIResults.prepare(items: rows, request: .init(workspace), now: temporary.ageEligibleAt)
        #expect(later.visibleIDs == [kept.id, readOnly.id])
        workspace.preferences.setKeep(.unreadable)
        let blocked = await AIResults.prepare(items: rows, request: .init(workspace))
        #expect(blocked.visibleIDs.count == 4 && blocked.eligibleBytes == 0)
        workspace.preferences.plan.status = .kept
        let unreadable = await AIResults.prepare(items: rows, request: .init(workspace))
        #expect(unreadable.visibleIDs.isEmpty)
    }

    @Test("Legacy active filters and named presets keep their eligibility flag after upgrading")
    @MainActor
    func legacyStatus() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let plan = #"{"profile":"Custom","days":4,"megabytes":2,"categories":["logs"],"tool":"Codex","eligibleOnly":true}"#
        let all = plan.replacingOccurrences(of: "true", with: "false")
        defaults.set(Data(plan.utf8), forKey: "ai.plan")
        defaults.set(Data("{\"Old\":\(plan),\"All\":\(all)}".utf8), forKey: "ai.presets")
        let preferences = AIPreferences(defaults: defaults)
        #expect(preferences.plan.status == .eligible)
        #expect(preferences.plan.profile == .custom && preferences.plan.categories == [.logs])
        #expect(preferences.presets["Old"] == preferences.plan)
        #expect(preferences.presets["All"]?.status == .all)
        preferences.plan.status = .protected
        preferences.savePreset("Protected")
        #expect(AIPreferences(defaults: defaults).presets["Protected"]?.status == .protected)
    }

    @Test("Recent activity ages out on time without losing the one-hour protection or changing saved periods")
    @MainActor
    func recentActivity() async throws {
        let defaultsName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let workspace = AIWorkspace(defaults: defaults)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func log(_ path: String, modified: Date) -> AIItem {
            AIItem(target: .mac, tool: "Codex", kind: .logs, path: path, bytes: 120,
                   modified: modified, fingerprint: path, protection: nil)
        }
        for period in AIPlan.RecentPeriod.allCases {
            let seconds = Double(period.rawValue) * 86_400
            let fresh = log("/new", modified: now)
            let expiring = log("/prior", modified: now.addingTimeInterval(-seconds + 10))
            let expired = log("/old", modified: now.addingTimeInterval(-seconds))
            let future = log("/future", modified: now.addingTimeInterval(30))
            let all = [expired, fresh, expiring, future]
            let plan = AIPlan(profile: .recent, recentPeriod: period)
            workspace.preferences.plan = plan
            workspace.preferences.savePreset(period.label)
            #expect(AIPreferences(defaults: defaults).presets[period.label] == plan)
            let request = AIResults.Request(workspace)
            let rows = await AIResults.prepare(items: all, request: request, now: now)
            #expect(rows.visibleIDs == [fresh.id, expiring.id])
            #expect(rows.visibleIDs == Set(all.filter { plan.matches($0, now: now) }.map(\.id)))
            #expect(rows.eligibleIDs == [expiring.id])
            #expect(rows.nextRefresh == now.addingTimeInterval(10))
            let later = await AIResults.prepare(items: all, request: request, now: now.addingTimeInterval(10))
            #expect(later.visibleIDs == [fresh.id] && later.nextRefresh == future.modified)
            let update = await AIResults.prepare(items: all, request: request, now: future.modified)
            #expect(update.nextRefresh == fresh.ageEligibleAt && update.eligibleIDs.isEmpty)
            let final = await AIResults.prepare(items: all, request: request, now: future.modified.addingTimeInterval(seconds))
            #expect(final.nextRefresh == nil && final.visibleIDs.isEmpty)
        }
    }

    @Test("Only matching items schedule age refreshes, even when many unrelated logs mature first")
    @MainActor
    func matchingRefresh() async {
        let workspace = AIWorkspace()
        workspace.search = "  needle  "
        workspace.preferences.plan.status = .eligible
        let hidden = sample("/other", kind: .logs, days: 0)
        let visible = AIItem(target: .mac, tool: "Codex", kind: .logs, path: "/needle",
                             bytes: 10, modified: hidden.modified.addingTimeInterval(30),
                             fingerprint: "sample", protection: nil)
        let items = Array(repeating: hidden, count: 10_000) + [visible]
        let query = AIResults.Request(workspace)
        let waiting = await AIResults.prepare(items: items, request: query, now: hidden.modified)
        #expect(waiting.nextRefresh == visible.ageEligibleAt && waiting.visibleIDs.isEmpty)
        let updated = await AIResults.prepare(items: items, request: query, now: visible.ageEligibleAt)
        #expect(updated.visibleIDs == [visible.id])
        #expect(updated.nextRefresh == nil && updated.eligibleBytes == 10)
    }

    @Test("Container skips survive relaunch by identity, without saving CLI names or IDs")
    @MainActor
    func pausedContainers() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AIPreferences(defaults: defaults)
        first.pause(.mac)
        #expect(first.pausedContainers.isEmpty)
        first.pause(docker)
        let saved = try #require(defaults.data(forKey: "ai.pausedContainers"))
        let text = String(decoding: saved, as: UTF8.self)
        #expect(!text.contains(docker.name) && !text.contains(docker.id) && !text.contains("private-image"))
        let second = AIPreferences(defaults: defaults)
        #expect(second.isPaused(AITarget(id: docker.id, name: "renamed", image: nil)))
        #expect(!second.isPaused(AITarget(id: "new", name: docker.name, image: docker.image)))
        second.resumeAllContainers()
        #expect(AIPreferences(defaults: defaults).pausedContainers.isEmpty)
    }

    @Test("Added roots default to active, remember pauses and drop paused paths when forgotten")
    @MainActor
    func pausedRoots() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let roots = ["/Volumes/Offline", "/Users/fixture/projects"]
        defaults.set(try JSONEncoder().encode(roots), forKey: "ai.roots")
        let first = AIPreferences(defaults: defaults)
        #expect(first.scanRoots == roots)
        first.includeRoot(roots[0], enabled: false)
        first.includeRoot("/unknown", enabled: false)
        let second = AIPreferences(defaults: defaults)
        #expect(second.roots == roots && second.scanRoots == [roots[1]])
        #expect(second.pausedRoots == [roots[0]])
        second.roots.removeFirst()
        let third = AIPreferences(defaults: defaults)
        #expect(third.pausedRoots.isEmpty)
        third.roots = roots
        #expect(third.scanRoots == roots)
    }

    @Test("Unreadable scan preferences keep folders and containers out until explicitly resumed")
    @MainActor
    func unreadableScanSettings() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let roots = ["/Volumes/First", "/Volumes/Second"]
        defaults.set(try JSONEncoder().encode(roots), forKey: "ai.roots")
        let invalid = Data("[".utf8)
        defaults.set(invalid, forKey: "ai.pausedRoots")
        defaults.set(invalid, forKey: "ai.scanOnLaunch")
        for data in [invalid, try JSONEncoder().encode(["invalid"])] {
            defaults.set(data, forKey: "ai.pausedContainers")
            let workspace = AIWorkspace(defaults: defaults)
            let preferences = workspace.preferences
            #expect(!preferences.scanOnLaunch && !preferences.includeDocker && preferences.scanRoots.isEmpty)
            #expect(workspace.notices.count == 2 && !workspace.canScanFolders)
            #expect(defaults.data(forKey: "ai.pausedRoots") == invalid)
            #expect(defaults.data(forKey: "ai.pausedContainers") == data)
        }
        let next = AIPreferences(defaults: defaults)
        next.includeRoot(roots[1], enabled: true)
        next.includeDocker = true
        #expect(next.folderWarning == nil && next.dockerWarning == nil)
        let restored = AIPreferences(defaults: defaults)
        #expect(restored.scanRoots == [roots[1]] && restored.includeDocker)
        #expect(restored.folderWarning == nil && restored.dockerWarning == nil)
        defaults.set("invalid", forKey: "ai.includeDocker")
        #expect(!AIPreferences(defaults: defaults).includeDocker)
    }

    @Test("Settings survive relaunch, and keep rules include surrounding folders but not siblings")
    @MainActor
    func preferences() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"projects":["Legacy"],"locations":[]}"#.utf8), forKey: "ai.keep")
        let first = AIWorkspace(defaults: defaults)
        #expect(first.preferences.keep.projects == ["Legacy"])
        first.preferences.roots = ["/Volumes/External/Example"]
        first.preferences.sort = .oldest
        first.preferences.plan = AIPlan(profile: .custom, days: 70, megabytes: 42, categories: [.logs])
        first.updateKeep { rules in
            rules.projects.insert("MyRepo")
            rules.locations.insert(.init(sample("/tmp/demo/data")))
        }
        let second = AIWorkspace(defaults: defaults)
        #expect(second.preferences.plan == first.preferences.plan)
        #expect(second.preferences.roots == first.preferences.roots)
        #expect(second.preferences.sort == .oldest)
        #expect(second.protection(sample("/private/tmp/demo/data/foo")) != nil)
        #expect(second.protection(sample("/tmp/demo")) != nil)
        #expect(second.protection(sample("/tmp/demo/data2")) == nil)
        #expect(second.protection(sample("/tmp/demo/data", target: docker)) == nil)
        #expect(second.protection(sample("/projects/MyRepo/.codex/log/example", target: docker)) != nil)
        second.preferences.history.record(AIReport(target: .mac, items: [sample()]), key: "fixture")
        second.preferences.trackHistory = false
        #expect(AIWorkspace(defaults: defaults).preferences.history.samples.isEmpty)
    }

    @Test("Saved filters are independent of live edits and persist without selections or paths")
    @MainActor
    func namedFilters() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = AIWorkspace(defaults: defaults)
        let prefs = workspace.preferences
        let plan = AIPlan(profile: .custom, days: 19, megabytes: 122, categories: [.logs],
                          tool: "Codex", status: .eligible)
        prefs.plan = plan
        workspace.search = "private-search"
        prefs.savePreset("   ")
        #expect(prefs.presets.isEmpty)
        prefs.savePreset("  My logs  ")
        prefs.plan.days = 20
        let restored = AIPreferences(defaults: defaults)
        #expect(restored.presets == ["My logs": plan])
        #expect(restored.plan.days == 20)
        prefs.savePreset("my LOGS")
        #expect(prefs.presets.count == 1)
        #expect(prefs.presets["My logs"]?.days == 20)
        let data = try #require(defaults.data(forKey: "ai.presets"))
        #expect(!String(decoding: data, as: UTF8.self).contains("private-search"))
        prefs.removePreset("My logs")
        #expect(AIPreferences(defaults: defaults).presets.isEmpty)
        #expect(prefs.plan.days == 20)
        #expect(workspace.selection.isEmpty)
    }

    @Test("Inspecting a tool or an unassigned project temporarily pauses saved filters but always honors keeps")
    @MainActor
    func inspectResults() async {
        let workspace = AIWorkspace()
        let unassigned = sample("/root/.codex/log/path", target: docker, kind: .logs)
        let project = sample("/work/Alpha/.codex/log/path", target: docker, kind: .logs)
        let items = [unassigned, project]
        let plan = AIPlan(profile: .custom, days: 200, status: .eligible)
        workspace.preferences.plan = plan
        workspace.updateKeep { _ = $0.locations.insert(.init(unassigned)) }
        workspace.search = "old search"
        workspace.category = .models
        workspace.inspect(.tool("Codex"), in: .target(docker))
        #expect(workspace.scope == .target(docker))
        #expect(workspace.category == nil && workspace.search.isEmpty)
        let tool = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(tool.visibleIDs.count == 2)
        #expect(tool.eligibleBytes == project.bytes)
        workspace.inspect(.project(nil))
        #expect(workspace.scope == .all)
        let other = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(other.visibleIDs == [unassigned.id])
        #expect(other.eligibleBytes == 0)
        workspace.focus = nil
        let resumed = await AIResults.prepare(items: items, request: .init(workspace))
        #expect(workspace.preferences.plan == plan)
        #expect(resumed.visibleIDs.isEmpty)
    }

    @Test("Coverage opens results on exact directory boundaries for one target and respects user keeps")
    @MainActor
    func coverageResults() async throws {
        let workspace = AIWorkspace()
        workspace.preferences.plan.status = .eligible
        let path = "/work/caf\u{e9}"
        let same = sample(path, target: docker)
        let log = sample(path + "/nested/item", target: docker)
        let others = [sample(path + "-other/item", target: docker), sample(path + "/nested/item"),
                      sample("/work/cafe\u{301}/nested/item", target: docker)]
        workspace.updateKeep { _ = $0.locations.insert(.init(log)) }
        let root = AICoverage(path: path + "/", state: .limited, detail: "Some entries unavailable")
        let folder = try #require(AIResultFocus.location(for: docker, coverage: root))
        workspace.inspect(folder, in: .target(docker))
        let result = await AIResults.prepare(items: others + [same, log], request: .init(workspace))
        #expect(result.visibleIDs == [same.id, log.id])
        #expect(result.eligibleBytes == 0)
        #expect(workspace.selection.isEmpty)
        workspace.scope = .target(.mac)
        #expect(workspace.focus == nil)
        #expect(workspace.preferences.plan.status == .eligible)
        let alias = AICoverage(path: "/tmp/project", state: .checked, detail: "")
        let mac = try #require(AIResultFocus.location(for: .mac, coverage: alias))
        #expect(mac.includes(sample("/private/tmp/project/one")))
        #expect(!mac.includes(sample("/private/tmp/projects/two")))
        let disk = try #require(AIResultFocus.location(for: .mac, coverage: .init(path: "/", state: .checked, detail: "")))
        #expect(disk.includes(sample("/var/data")))
        #expect(AIResultFocus.location(for: docker, coverage: .init(path: "offline", state: .limited, detail: "")) == nil)
        #expect(AIResultFocus.location(for: docker, coverage: .init(path: "/mnt", state: .excluded, detail: "")) == nil)
    }

    @Test("Saved Docker rules follow container identity through a rename and never transfer to a reused name")
    func keptContainer() throws {
        let renamed = AITarget(id: docker.id, name: "renamed", image: docker.image)
        let replacement = AITarget(id: "different-id", name: docker.name, image: docker.image)
        let old = AIKeepRules.Location(target: docker, path: "/data")
        let current = AIKeepRules.Location(target: renamed, path: "/data")
        var rules = AIKeepRules(locations: [old, current])
        #expect(rules.locations.count == 1)
        #expect(rules.protects(sample("/data/log", target: renamed)))
        #expect(!rules.protects(sample("/data/log", target: replacement)))
        rules.locations.remove(current)
        #expect(!rules.protects(sample("/data/log", target: docker)))
    }

    @Test("A decodable but invalid keep path blocks cleanup without overwriting the saved rules")
    @MainActor
    func invalidKeepPath() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for path in ["relative/folder", "/private/../unexpected", "/bad\0name"] {
            let stored = try JSONEncoder().encode(AIKeepRules(locations: [.init(target: .mac, path: path)]))
            defaults.set(stored, forKey: "ai.keep")
            let workspace = AIWorkspace(defaults: defaults)
            #expect(workspace.preferences.keep.isUnreadable)
            #expect(workspace.protection(sample()) != nil)
            #expect(defaults.data(forKey: "ai.keep") == stored)
        }
    }

    @Test("Manual keep rules honor Mac aliases and folder boundaries without changing Docker")
    func manualFolderKeeps() {
        let rules = AIKeepRules(locations: [
            .init(target: .mac, path: "/tmp"),
            .init(target: .mac, path: "/System/Volumes/Data/Users/test/dev")
        ])
        #expect(rules.protects(sample("/private/tmp/agent/log")))
        #expect(rules.protects(sample("/Users/test/dev/child")))
        #expect(rules.protects(sample("/Users/test")))
        #expect(!rules.protects(sample("/Users/test/developer")))
        #expect(!rules.protects(sample("/tmp/log", target: docker)))
        let wholeDrive = AIKeepRules(locations: [.init(target: .mac, path: "/")])
        #expect(wholeDrive.protects(sample("/Users/test/dev")))
        #expect(!wholeDrive.protects(sample("/root/dev", target: docker)))
    }

    @Test("Updating a large keep list refreshes both current selection guards and background eligibility")
    @MainActor
    func keepIndex() async {
        let workspace = AIWorkspace()
        let rules = (0..<1_000).map { AIKeepRules.Location(target: .mac, path: "/tmp/Repo-\($0)/changes") }
        workspace.updateKeep { $0.locations.formUnion(rules) }
        let protected = [sample("/private/tmp/repo-4"), sample("/tmp/repo-44/changes/file"),
                         sample("/System/Volumes/Data/private/tmp/REPO-444/changes"), sample("/tmp")]
        let others = [sample("/tmp/repo-4000"), sample("/tmp/repo-4/changes-other"),
                      sample("/tmp/Repo-44/changes/file", target: docker)]
        for item in protected { #expect(workspace.protection(item) == "Always keep") }
        for item in others { #expect(workspace.protection(item) == nil) }
        let before = AIResults.Request(workspace)
        workspace.updateKeep { $0.locations.removeAll() }
        let after = AIResults.Request(workspace)
        #expect(before != after)
        let old = await AIResults.prepare(items: protected + others, request: before)
        let current = await AIResults.prepare(items: protected + others, request: after)
        #expect(old.eligibleBytes == others.totalBytes)
        #expect(current.eligibleBytes == (protected + others).totalBytes)
        for item in protected { #expect(workspace.protection(item) == nil) }
    }

    @Test("History separates deep scans, custom roots and unavailable targets")
    func history() throws {
        var history = AIHistory()
        let quick = AIHistory.key(for: .mac, mode: .quick, roots: [])
        let deep = AIHistory.key(for: .mac, mode: .deep, roots: [])
        let custom = AIHistory.key(for: .mac, mode: .quick, roots: ["/a"])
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

    @Test("Changing a configured tool home starts a new Mac baseline without persisting the path")
    @MainActor
    func overrideHistory() throws {
        func workspace(_ environment: [String: String]) -> AIWorkspace {
            let mac = MacAIService(home: "/Users/example", temporaryDirectories: [], environment: environment) { _ in }
            return AIWorkspace(mac: mac)
        }
        let standard = workspace([:])
        let custom = workspace(["CODEX_HOME": "/tmp/custom-store", "HF_HOME": "/private/hf"])
        let alias = workspace(["HF_HOME": "/private/hf", "CODEX_HOME": "/private/tmp/custom-store"])
        let otherTool = workspace(["CLAUDE_CONFIG_DIR": "/tmp/custom-store", "HF_HOME": "/private/hf"])
        #expect(standard.historyKey(.mac) == workspace(["CODEX_HOME": "/Users/example/.codex"]).historyKey(.mac))
        #expect(standard.historyKey(.mac) != custom.historyKey(.mac))
        #expect(custom.historyKey(.mac) == alias.historyKey(.mac))
        #expect(otherTool.historyKey(.mac) != custom.historyKey(.mac))
        #expect(custom.historyKey(docker) == standard.historyKey(docker))
        var history = AIHistory()
        history.record(AIReport(target: .mac, items: [sample()]), key: custom.historyKey(.mac))
        #expect(history.comparison(key: standard.historyKey(.mac), days: 0) == nil)
        #expect(history.comparison(key: alias.historyKey(.mac), days: 0)?.readings.count == 1)
        let encoded = try JSONEncoder().encode(history)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("custom-store"))
    }

    @Test("Trend inspection snaps to actual complete readings in one scope, including empty results")
    func trend() throws {
        var history = AIHistory()
        let now = Date(timeIntervalSinceReferenceDate: 99 * 86_400)
        let original = AIReport(target: .mac, items: [sample(bytes: 80)])
        let old = now.addingTimeInterval(-15 * 86_400)
        history.record(original, key: "local", time: old)
        history.record(AIReport(target: .mac), key: "local", time: now.addingTimeInterval(-4 * 86_400))
        history.record(original, key: "other", time: now.addingTimeInterval(-3 * 86_400))
        history.record(AIReport(target: .mac, warnings: ["stopped"]), key: "local", time: now.addingTimeInterval(-86_400))
        history.record(AIReport(target: .mac, items: [sample(bytes: 60)]), key: "local", time: now)
        let trend = try #require(history.comparison(key: "local", days: 14))
        #expect(trend.readings.map(\.bytes) == [80, 0, 60])
        #expect(trend.previous?.time == old)
        #expect(trend.change == -20)
        #expect(trend.nearest(to: nil).bytes == 60)
        #expect(trend.nearest(to: now.addingTimeInterval(-3 * 86_400)).bytes == 0)
        #expect(trend.nearest(to: .distantPast).time == old)
        #expect(history.comparison(key: "local", days: 1)?.change == 60)
    }

    @Test("Weekly and previous-scan baselines survive thousands of hourly readings across targets")
    func weeklyHistory() throws {
        var history = AIHistory()
        let baseline = Date.now.addingTimeInterval(-7 * 86_400)
        let keys = (0..<32).map { "target-\($0)" }
        let report = AIReport(target: .mac, items: [sample()])
        for hour in 0...(7 * 24) {
            let time = baseline.addingTimeInterval(Double(hour) * 3_600)
            for key in keys { history.record(report, key: key, time: time) }
        }
        let stored = try JSONEncoder().encode(history)
        let restored = try JSONDecoder().decode(AIHistory.self, from: stored)
        #expect(restored.samples.count <= keys.count * 10)
        for key in keys {
            #expect(restored.comparison(key: key, days: 7)?.previous?.time == baseline)
            #expect(restored.comparison(key: key, days: 0)?.previous?.time ==
                    baseline.addingTimeInterval(167 * 3_600))
        }
    }

    @Test("A different exclusion set or Docker scan depth starts a fresh comparison")
    func coverageChanges() throws {
        let quick = AIHistory.key(for: docker, mode: .quick, roots: [])
        #expect(quick != AIHistory.key(for: docker, mode: .deep, roots: []))
        let changed = AIHistory.key(for: docker, mode: .quick, roots: [], excluded: ["/mount", "/cache"])
        #expect(changed == AIHistory.key(for: docker, mode: .quick, roots: [], excluded: ["/cache", "/mount", "/cache"]))
        #expect(changed != quick)
        #expect(AIHistory.key(for: docker, mode: .quick, roots: [], excluded: ["/café"]) !=
                AIHistory.key(for: docker, mode: .quick, roots: [], excluded: ["/cafe\u{301}"]))
        var history = AIHistory()
        history.record(AIReport(target: docker, items: [sample(target: docker)]), key: quick,
                       time: .now.addingTimeInterval(-60))
        let excluded = AICoverage(path: "/mount", state: .excluded, detail: "Mounted")
        #expect(history.record(AIReport(target: docker, coverage: [excluded]), key: changed) == nil)
        #expect(history.comparison(key: changed, days: 0)?.previous == nil)
        let encoded = try JSONEncoder().encode(history)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("mount"))
    }

    @Test("History expires after 30 days even on incomplete scans and before the first rescan")
    @MainActor
    func retention() throws {
        var history = AIHistory()
        history.record(AIReport(target: .mac, items: [sample()]), key: "old",
                       time: Date.now.addingTimeInterval(-31 * 86_400))
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode(history), forKey: "ai.history")
        let prefs = AIPreferences(defaults: defaults)
        #expect(prefs.history.samples.isEmpty)
        let saved = try #require(defaults.data(forKey: "ai.history"))
        #expect(try JSONDecoder().decode(AIHistory.self, from: saved).samples.isEmpty)
        history.record(AIReport(target: .mac, warnings: ["Incomplete"]), key: "another")
        #expect(history.samples.isEmpty)
    }

    @Test("History scope churn evicts the least recently scanned target")
    func scopeLimit() {
        var history = AIHistory()
        let report = AIReport(target: .mac, items: [sample()])
        let start = Date.now.addingTimeInterval(-600)
        for index in 0..<256 {
            history.record(report, key: "\(index)", time: start.addingTimeInterval(Double(index)))
        }
        history.record(report, key: "0", time: start.addingTimeInterval(300))
        history.record(report, key: "new", time: start.addingTimeInterval(301))
        #expect(history.comparison(key: "0", days: 0)?.previous != nil)
        #expect(history.comparison(key: "1", days: 0) == nil)
        #expect(history.comparison(key: "new", days: 0) != nil)
    }

    @Test("Expanded discovery starts a new baseline without erasing or comparing old inventory readings")
    func expandedHistory() throws {
        let now = Date.now
        let day: TimeInterval = 86_400
        let oldTime = now.addingTimeInterval(-10 * day)
        let cases: [(AITarget, Bool, [String], String)] = [
            (.mac, false, [], "mac\0quick"),
            (.mac, false, ["/fixture"], "mac\0quick\0/fixture"),
            (.mac, true, [], "mac\0deep"),
            (docker, false, [], docker.id),
            (docker, true, [], docker.id + "\0deep")
        ]
        let previousCatalog = cases.map { ($0.0, $0.1, $0.2, "inventory-v2\0" + $0.3) }
        for (target, deep, roots, original) in cases + previousCatalog {
            let oldKey = Data(SHA256.hash(data: Data(original.utf8))).base64EncodedString()
            let newKey = AIHistory.key(for: target, mode: deep ? .deep : .quick, roots: roots)
            let saved = """
            {"samples":[{"key":"\(oldKey)","time":\(oldTime.timeIntervalSinceReferenceDate),"tools":{"Codex":1024}}]}
            """
            var history = try JSONDecoder().decode(AIHistory.self, from: Data(saved.utf8))
            let baseline = AIReport(target: target, items: [sample(target: target, bytes: 8_000_000_000)])
            #expect(history.record(baseline, key: newKey, time: now.addingTimeInterval(-8 * day)) == nil)
            #expect(history.comparison(key: newKey, days: 1)?.previous == nil)
            #expect(history.record(baseline, key: newKey, time: now.addingTimeInterval(-2 * day)) == 0)
            let next = AIReport(target: target, items: [sample(target: target, bytes: 8_000_000_042)])
            #expect(history.record(next, key: newKey, time: now) == 42)
            let stored = try JSONEncoder().encode(history)
            let restored = try JSONDecoder().decode(AIHistory.self, from: stored)
            #expect(restored.comparison(key: oldKey, days: 0)?.current.bytes == 1024)
            #expect(restored.comparison(key: newKey, days: 7)?.change == 42)
            #expect(restored.comparison(key: newKey, days: 1)?.change == 42)
        }
    }

    @Test("Coverage search separates omissions from intended exclusions and leaves full inventory status unchanged")
    func coverageFilters() throws {
        let report = AIReport(target: docker, items: [sample(target: docker)], warnings: ["Skipped unreadable entries"],
                              coverage: [
                                .init(path: "/src", state: .checked, detail: "Scanned"),
                                .init(path: "/src/out", state: .excluded, detail: "Mount"),
                                .init(path: "/src/more", state: .limited, detail: "Budget reached"),
                                .init(path: "/work/private", state: .denied, detail: "Access denied"),
                                .init(path: "/offline", state: .unavailable, detail: "Offline")
                              ])
        func filtered(_ mode: AICoverageSection.Filter, _ query: String) -> AICoverageSection? {
            AICoverageSection(target: docker, report: report, filter: mode, query: query)
        }
        let issues = try #require(filtered(.issues, "private-image"))
        #expect(issues.rows.map(\.state) == [.limited, .denied, .unavailable])
        #expect(issues.warnings == report.warnings)
        #expect(filtered(.issues, " BUDGET ")?.rows.map(\.path) == ["/src/more"])
        #expect(filtered(.issues, "unreadable")?.warnings == report.warnings)
        #expect(filtered(.issues, "Mount") == nil)
        #expect(filtered(.excluded, "src")?.rows.map(\.state) == [.excluded])
        #expect(filtered(.all, "secret-container")?.rows.count == 5)
        #expect(AICoverageSection(target: docker, report: nil, filter: .issues, query: "") != nil)
        #expect(AICoverageSection(target: docker, report: nil, filter: .excluded, query: "") == nil)
        #expect(!AIHistory.complete(report))
        let export = AIShareReport(reports: [report], incomplete: false, mode: .deep, dockerDiscovery: .listed)
        #expect(!export.complete)
        #expect(export.coverage.checked == 1 && export.coverage.excluded == 1)
        #expect(export.coverage.limited == 1 && export.coverage.denied == 1 && export.coverage.unavailable == 1)
    }

    @Test("Model filters distinguish partial downloads, missing metadata and bytes allocated in a different store")
    func modelFilters() {
        let store = sample("/cache/models", kind: .models)
        let version = AIModelStore.Version(name: "release-2", bytes: 512, sharedBytes: 512, exclusiveBytes: nil, missingFiles: 1)
        let external = AIModelStore(item: store, versions: [version], externalSharedBytes: 512)
        let download = AIModelStore(item: store, incompleteFiles: 2)
        let inventory = AIModelInventory([external, download])
        #expect(inventory.matches(.shared, query: " RELEASE-2 ").count == 1)
        #expect(AIModelFilter.limited.includes(external))
        #expect(!AIModelFilter.downloads.includes(external))
        #expect(inventory.matches(.shared, query: "release-3").isEmpty)
        #expect(inventory.matches(.downloads, query: "cache").count == 1)
        #expect(!AIModelFilter.limited.includes(download))
        #expect(!AIModelFilter.shared.includes(download))
        #expect(AIModelFilter.limited.includes(AIModelStore(item: store, warning: "unknown")))
    }

    @Test("Exports include aggregate platform totals only")
    func export() throws {
        let report = AIReport(target: docker, items: [sample(target: docker)], warnings: ["sensitive-warning"],
                              coverage: [.init(path: "/private/source", state: .excluded, detail: "secret mount")])
        let export = AIShareReport(reports: [report], incomplete: false, mode: .deep, dockerDiscovery: .listed)
        let payload = String(decoding: try JSONEncoder().encode(export), as: UTF8.self)
        for secret in ["private", "secret", "container-id", "session.jsonl", "sensitive-warning", "Codex"] {
            #expect(!payload.contains(secret))
        }
        #expect(!export.complete)
        #expect(export.coverage.excluded == 1)
        #expect(export.mode == .deep)
        #expect(export.dockerDiscovery == .listed)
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
