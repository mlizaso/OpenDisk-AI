import Foundation
import Observation

private extension AIScanMode {
    func scan(_ mac: MacAIService, roots: [String], progress: (@Sendable (Int) -> Void)? = nil) async -> AIReport {
        switch self {
        case .folders: await mac.scanFolders(roots, progress: progress)
        case .quick, .deep: await mac.scan(deep: self == .deep, additionalRoots: roots, progress: progress)
        }
    }
}

enum AIScope: Hashable {
    case all, containers, target(AITarget)

    func includes(_ target: AITarget) -> Bool {
        switch self {
        case .all: true
        case .containers: target != .mac
        case .target(let chosen): target == chosen
        }
    }
}

struct AIGroup: Identifiable, Sendable {
    struct ID: Hashable {
        let target: AITarget
        let tool: String
        let kind: AIKind
    }

    let id: ID
    let items: [AIItem]
    let bytes: Int64

    static func make(from items: [AIItem], query: String, kind: AIKind?, allocation: AIAllocation? = nil,
                     sort: AIResultSort = .largest) -> [Self] {
        var search = AIItemSearch(query)
        let filtered = search.term.isEmpty && kind == nil ? items : items.filter { item in
            (kind == nil || item.kind == kind) && search.matches(item)
        }
        let groups = Dictionary(grouping: filtered) { ID(target: $0.target, tool: $0.tool, kind: $0.kind) }
        let sizes = allocation ?? AIAllocation(filtered)
        var result = [AIGroup]()
        for (key, values) in groups {
            guard !Task.isCancelled else { return [] }
            var comparisons = 0
            let ordered = try? values.sorted { lhs, rhs in
                comparisons += 1
                if comparisons.isMultiple(of: 4096) { try Task.checkCancellation() }
                return sort.precedes(lhs, rhs)
            }
            guard let ordered else { return [] }
            result.append(AIGroup(id: key, items: ordered, bytes: sizes.total(values)))
        }
        return result.sorted(by: sort.precedes)
    }
}

extension Array where Element == AIItem {
    var totalBytes: Int64 {
        AIAllocation(self).total(self)
    }
}

extension AIKind {
    var title: String {
        switch self {
        case .scratch: "Agent scratch"
        case .sessions: "Sessions"
        case .caches: "Caches"
        case .generated: "Generated files"
        case .models: "Local models"
        case .logs: "Logs"
        }
    }
}

@MainActor
@Observable
final class AIWorkspace {
    private let mac: MacAIService
    private let docker: DockerAIService

    let preferences: AIPreferences

    init(mac: MacAIService = MacAIService(), docker: DockerAIService = DockerAIService(),
         defaults: UserDefaults? = nil) {
        self.mac = mac
        self.docker = docker
        preferences = AIPreferences(defaults: defaults)
    }

    private(set) var targets: [AITarget] = [.mac]
    private(set) var skippedContainers: [AITarget] = []
    private(set) var reports: [AITarget: AIReport] = [:]
    @ObservationIgnored private var completedTargets = Set<AITarget>()
    private(set) var dockerError: String?
    private(set) var discovering = false
    private(set) var discovered = false
    private(set) var scannedWithDocker: Bool?
    private(set) var refreshingDocker = false
    private(set) var checkedDockerAt: Date?
    @ObservationIgnored private var passID = 0
    private(set) var retrying: AITarget?
    private(set) var checkedAt: [AITarget: Date] = [:]
    private(set) var scanRoots: [String] = []
    private(set) var revision = 0
    private(set) var growthNotice: String?
    @ObservationIgnored private var indexed: [String: AIItem] = [:]
    private(set) var lastScan: Date?
    private(set) var cancelled = false
    @ObservationIgnored private var fullScanPending = false
    @ObservationIgnored private var duplicates = AIDuplicates.Safeguards()
    private(set) var duplicateLimits = AIDuplicates.SelectionLimits()
    var protectedDuplicateIDs: Set<String> { duplicateLimits.protectedIDs }
    private(set) var selectionBytes: Int64 = 0
    private(set) var selection: [String: AIItem] = [:] {
        didSet {
            duplicateLimits = duplicates.limits(in: selection)
            selectionBytes = Array(selection.values).totalBytes
        }
    }
    private(set) var receipts: [AIReceipt] = []
    private(set) var removalCount = 0
    private(set) var stoppingCleanup = false
    private(set) var scanning = false
    private(set) var scanMode = AIScanMode.quick
    private(set) var foldersChecked = 0
    private var task: Task<Void, Never>?
    var scope = AIScope.all {
        didSet {
            if oldValue != scope {
                switch focus {
                case .location, .projectSource: focus = nil
                default: break
                }
            }
        }
    }
    var focus: AIResultFocus?
    var panel: AIPanel?
    var search = ""
    var category: AIKind?

    func inspect(_ focus: AIResultFocus, in scope: AIScope = .all) {
        self.scope = scope
        category = nil
        search = ""
        self.focus = focus
    }

    var dockerStatus: String {
        if !(scannedWithDocker ?? preferences.includeDocker) { return "Docker excluded" }
        if discovering { return "Finding containers…" }
        if dockerError != nil { return "Docker unavailable" }
        if !discovered { return "Docker not checked" }
        let count = targets.count - 1
        if !skippedContainers.isEmpty { return "\(count) included · \(skippedContainers.count) skipped" }
        return count == 0 ? "No running containers" : (count == 1 ? "1 container" : "\(count) containers")
    }

    var busy: Bool { scanning || removalCount > 0 }
    var allItems: [AIItem] { targets.flatMap { reports[$0]?.items ?? [] } }
    var visibleCount: Int {
        targets.reduce(0) { $0 + (scope.includes($1) ? reports[$1]?.items.count ?? 0 : 0) }
    }
    var visibleItems: [AIItem] {
        if case .target(let target) = scope { return reports[target]?.items ?? [] }
        if targets.count == 1 { return scope.includes(.mac) ? reports[.mac]?.items ?? [] : [] }
        return targets.filter(scope.includes).flatMap { reports[$0]?.items ?? [] }
    }
    var visibleWarning: String? {
        if scope == .all { return notices.first }
        return targets.filter(scope.includes).compactMap { reports[$0]?.warnings.first }.first
    }
    var chosen: [AIItem] {
        selection.values.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
    var notices: [String] {
        var result = [preferences.folderWarning, preferences.dockerWarning].compactMap { $0 }
        if let dockerError { result.append("Docker • " + dockerError) }
        for target in targets {
            result += reports[target]?.warnings.map { target.name + " • " + $0 } ?? []
        }
        if cancelled { result.insert("Scan stopped. Partial results are read-only.", at: 0) }
        return result
    }

    var shareReport: AIShareReport {
        // Describe the inventory on screen, even if settings have since changed.
        let discovery: AIShareReport.DockerDiscovery
        if scannedWithDocker == false { discovery = .excluded }
        else if discovered { discovery = .listed }
        else if dockerError != nil { discovery = .unavailable }
        else { discovery = .notChecked }
        return AIShareReport(reports: Array(reports.values),
                             incomplete: busy || cancelled || reports.count != targets.count,
                             mode: scanMode, dockerDiscovery: discovery, skippedContainers: skippedContainers.count)
    }

    func protection(_ item: AIItem, at now: Date = .now) -> String? {
        if preferences.keep.isUnreadable { return "Check Always keep settings" }
        if preferences.keepIndex.protects(item) { return "Always keep" }
        if protectedDuplicateIDs.contains(item.id) { return "Keep one verified copy" }
        return item.blockedReason(at: now)
    }

    func registerVerified(_ result: AIDuplicates.Result) -> Bool {
        guard !busy, result.groups.allSatisfy({ group in
            group.items.count > 1 &&
            group.items.allSatisfy { indexed[$0.id] == $0 }
        }) else { return false }
        duplicates.register(result)
        var proposed = selection
        duplicates.preserveOne(in: &proposed, previous: selection)
        selection = proposed
        return true
    }

    func selectOlderCopies(in group: AIDuplicates.Group) {
        guard !busy, duplicates.contains(group) else { return }
        let newest = group.newest
        // First release any old choice of survivor. Other duplicate groups
        // and all normal protections still apply to the resulting selection.
        select(group.items, enabled: false)
        select(group.items.filter { $0.id != newest.id }, enabled: true)
    }

    func updateKeep(_ edit: (inout AIKeepRules) -> Void) {
        guard !busy, !preferences.keep.isUnreadable else { return }
        var rules = preferences.keep
        edit(&rules)
        if !rules.projects.isSubset(of: preferences.keep.projects) {
            rules.rememberScratch(in: allItems)
        }
        preferences.setKeep(rules)
        selection = selection.filter { !preferences.keepIndex.protects($0.value) }
    }

    func keepMacLocations(_ urls: [URL]) {
        updateKeep { rules in
            for url in urls where url.isFileURL {
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                rules.locations.insert(.init(target: .mac, path: path))
            }
        }
    }

    func resetUnreadableKeepRules() {
        guard !busy, preferences.keep.isUnreadable else { return }
        clear()
        preferences.setKeep(AIKeepRules())
    }

    func select(_ items: [AIItem], enabled: Bool) {
        guard !busy else { return }
        var proposed = selection
        for item in items where indexed[item.id] == item && (!enabled || protection(item) == nil) {
            proposed[item.id] = enabled ? item : nil
        }
        if enabled { duplicates.preserveOne(in: &proposed, previous: selection) }
        selection = proposed
    }

    func clear() { selection.removeAll() }

    // An open menu may still refer to the previous search or scan. Only
    // apply the batch that produced the displayed eligibility estimate.
    func selectVisible(_ result: AIResults, group: AIGroup.ID? = nil, enabled: Bool) {
        guard !busy, result.request == AIResults.Request(self, wakeRevision: result.request.wakeRevision) else { return }
        if let refresh = result.nextRefresh, refresh <= Date.now { return }
        if let group {
            guard let available = result.eligible[group] else { return }
            select(available, enabled: enabled)
        } else if enabled {
            select(result.eligibleIDs.compactMap { indexed[$0] }, enabled: true)
        } else {
            selection = selection.filter { !result.visibleIDs.contains($0.key) }
        }
    }

    // A tool may immediately replace a log or cache. Report a path that is
    // present again without implying that it still has the same contents.
    func receiptMatches(_ shown: [AIReceipt]) -> (unfinished: Set<String>, listedAgain: Set<String>) {
        guard !busy else { return ([], []) }
        var unfinished = Set<String>(), listedAgain = Set<String>()
        for receipt in shown where indexed[receipt.item.id] != nil {
            if receipt.outcome == .completed { listedAgain.insert(receipt.item.id) }
            else { unfinished.insert(receipt.item.id) }
        }
        return (unfinished, listedAgain)
    }

    private func clearSnapshotFocus() {
        switch focus {
        case .changes, .unfinished, .listedAgain: focus = nil
        default: break
        }
    }

    func cleanSubset(_ reviewed: [AIItem], from original: [AIItem]) {
        guard !busy, !reviewed.isEmpty, original == chosen else { return }
        let included = Set(reviewed.map(\.id))
        guard original.filter({ included.contains($0.id) }) == reviewed else { return }
        selection = selection.filter { included.contains($0.key) }
        clean(reviewed)
    }

    func scanOnFirstAppearance() {
        guard preferences.scanOnLaunch, lastScan == nil, !cancelled else { return }
        start()
    }

    func start(deep: Bool = false) {
        start(mode: deep ? .deep : .quick)
    }

    var canScanFolders: Bool { !busy && selection.isEmpty && !preferences.scanRoots.isEmpty }

    func scanFolders() {
        guard canScanFolders else { return }
        // Folder discoveries are read-only, so saved "Eligible" filters
        // would hide the entire new inventory. Pause them without editing.
        inspect(.folders, in: .target(.mac))
        start(mode: .folders)
    }

    private func start(mode: AIScanMode) {
        guard !busy else { return }
        if mode != .folders && scanMode == .folders { focus = nil }
        scanMode = mode
        scanning = true
        clear()
        task = Task { await scan() }
    }

    func stop() {
        if scanning { task?.cancel() }
    }

    var canRefreshDocker: Bool {
        !busy && scanMode != .folders && preferences.includeDocker && completedTargets.contains(.mac)
            && !selection.values.contains { $0.target != .mac }
    }

    func canPauseContainer(_ target: AITarget) -> Bool {
        !busy && !cancelled && discovered && target != .mac && targets.contains(target) &&
            !selection.values.contains { $0.target == target }
    }

    // Discard just this target. Other selections and reports stay valid.
    func pauseContainer(_ target: AITarget) {
        guard canPauseContainer(target) else { return }
        preferences.pause(target)
        skippedContainers.append(target)
        targets.removeAll { $0 == target }
        discardReport(for: target)
        if scope == .target(target) { scope = .containers }
        clearSnapshotFocus()
        growthNotice = nil
        revision += 1
    }

    private func discardReport(for target: AITarget) {
        for item in reports.removeValue(forKey: target)?.items ?? [] { indexed[item.id] = nil }
        checkedAt[target] = nil
        completedTargets.remove(target)
    }

    // Re-list running containers after Docker starts or the user changes
    // projects. Leave the potentially expensive Mac pass and its review intact.
    func refreshDocker() {
        guard canRefreshDocker else { return }
        scanning = true
        refreshingDocker = true
        task = Task { await scan(dockerOnly: true) }
    }

    func stopCleanup() {
        // Don't interrupt an in-flight move or container command. Its receipt
        // must describe what actually happened, and the refresh must still run.
        if removalCount > 0 { stoppingCleanup = true }
    }

    func canRetry(_ target: AITarget) -> Bool {
        guard !busy, targets.contains(target) else { return false }
        if target == .mac {
            if scanMode == .folders { return canScanFolders }
            // A new Mac inventory invalidates verified duplicate groups. Preserve
            // pending Mac choices until the user explicitly reviews or clears them.
            return (lastScan != nil || cancelled) && !selection.values.contains { $0.target == .mac }
        }
        return preferences.includeDocker && !preferences.isPaused(target)
    }

    func retry(_ target: AITarget) {
        guard canRetry(target) else { return }
        retrying = target
        scanning = true
        let roots = preferences.scanRoots
        task = Task {
            let result: AIReport
            if target == .mac {
                result = await scanMode.scan(mac, roots: roots)
            } else {
                result = await docker.scan(target, deep: scanMode == .deep)
            }
            if !Task.isCancelled {
                if target == .mac {
                    scanRoots = roots
                    duplicates = AIDuplicates.Safeguards()
                    duplicateLimits = AIDuplicates.SelectionLimits()
                }
                for item in reports[target]?.items ?? [] { indexed[item.id] = nil }
                record(result)
                if !selection.isEmpty {
                    selection = selection.filter { id, item in
                        item.target != target || (indexed[id] == item && protection(item) == nil)
                    }
                }
                if cancelled {
                    // A target retry cannot replace interrupted Docker discovery.
                    // Publish history only once the requested pass is accounted for.
                    let listed = scannedWithDocker != true || discovered || dockerError != nil
                    if listed && targets.allSatisfy(completedTargets.contains) {
                        cancelled = false
                        if fullScanPending {
                            lastScan = .now
                            fullScanPending = false
                        }
                        if discovered { checkedDockerAt = .now }
                        finishHistory(targets)
                    }
                } else {
                    finishHistory([target])
                }
            } else {
                finishHistory([])
            }
            scanning = false
            retrying = nil
            task = nil
        }
    }

    private func record(_ report: AIReport, completed: Bool = true) {
        clearSnapshotFocus()
        if completed { completedTargets.insert(report.target) }
        var rules = preferences.keep
        rules.rememberScratch(in: report.items)
        if rules != preferences.keep { preferences.setKeep(rules) }
        reports[report.target] = report
        checkedAt[report.target] = .now
        for item in report.items { indexed[item.id] = item }
        revision += 1
    }

    func historyKey(_ target: AITarget) -> String {
        let excluded = reports[target]?.coverage.compactMap { $0.state == .excluded ? $0.path : nil } ?? []
        return AIHistory.key(for: target, mode: scanMode, roots: scanRoots, excluded: excluded,
                             overrides: mac.historyOverrides)
    }

    var comparisonLocations: [AIPinnedScan.Location] {
        guard preferences.trackHistory, !busy, !cancelled else { return [] }
        return targets.compactMap { target in
            guard let report = reports[target], AIHistory.complete(report),
                  let time = checkedAt[target] else { return nil }
            return AIPinnedScan.Location(target: target, scope: historyKey(target), checked: time, items: report.items)
        }
    }

    func pinScan() {
        let locations = comparisonLocations
        guard !locations.isEmpty else { return }
        preferences.history.pinned = AIPinnedScan(mode: scanMode, locations: locations)
    }

    private func finishHistory(_ completed: [AITarget]) {
        growthNotice = nil
        guard preferences.trackHistory else { return }
        var history = preferences.history
        history.prune()
        var growth: Int64 = 0
        for target in completed {
            guard let report = reports[target], let time = checkedAt[target] else { continue }
            let key = historyKey(target)
            guard history.comparison(key: key, days: 0)?.current.time != time,
                  let delta = history.record(report, key: key, time: time) else { continue }
            if delta > 0 { growth += min(Int64.max - growth, delta) }
        }
        preferences.history = history
        if preferences.notify && growth > 0 && growth / 1_000_000 >= preferences.thresholdMB {
            let message = "Growing locations added \(ByteFormatter.formatFileSize(growth)) since their previous scans."
            growthNotice = message
            Task { await AIGrowthAlerts.post(message) }
        }
    }

    private func scan(dockerOnly: Bool = false) async {
        clearSnapshotFocus()
        // A stopped Docker refresh leaves the previous Mac pass intact.
        // Only a full pass or its recovery can advance the full-scan clock.
        if !dockerOnly { fullScanPending = true }
        passID &+= 1
        let pass = passID
        defer {
            scanning = false
            discovering = false
            refreshingDocker = false
            cancelled = Task.isCancelled
            if !cancelled {
                let full = fullScanPending
                fullScanPending = false
                if full { lastScan = .now }
                if discovered { checkedDockerAt = .now }
                finishHistory(full ? targets : Array(targets.dropFirst()))
            } else {
                finishHistory([])
            }
            if case .target(let target) = scope, !targets.contains(target) {
                scope = dockerOnly ? .containers : .all
            }
            task = nil
        }
        if dockerOnly {
            for target in targets where target != .mac { discardReport(for: target) }
        } else {
            reports = [:]
            completedTargets.removeAll(keepingCapacity: true)
            duplicates = AIDuplicates.Safeguards()
            duplicateLimits = AIDuplicates.SelectionLimits()
            checkedAt = [:]
            indexed.removeAll(keepingCapacity: true)
            scanRoots = preferences.scanRoots
            foldersChecked = 0
        }
        revision += 1
        discovered = false
        checkedDockerAt = nil
        targets = [.mac]
        skippedContainers = []
        dockerError = nil
        let includeDocker = scanMode != .folders && (dockerOnly || preferences.includeDocker)
        scannedWithDocker = includeDocker
        discovering = includeDocker
        cancelled = false
        let mac = self.mac
        let docker = self.docker
        let mode = scanMode
        let roots = scanRoots
        await withTaskGroup(of: ScanResult.self) { group in
            if !dockerOnly {
                group.addTask {
                    .report(await mode.scan(mac, roots: roots) { count in
                        Task { @MainActor in
                            if self.scanning && self.passID == pass && self.reports[.mac] == nil {
                                self.foldersChecked = max(count, self.foldersChecked)
                            }
                        }
                    })
                }
            }
            if includeDocker {
                group.addTask {
                    do { return .list(try await docker.containers()) }
                    catch { return .unavailable(error.localizedDescription) }
                }
            }
            var queued = [AITarget]()
            var activeContainers = 0
            while let result = await group.next() {
                if Task.isCancelled {
                    // Drain only work already in flight. A stopped scan must not
                    // schedule new containers or publish partial totals as history.
                    if case .report(var partial) = result, !partial.items.isEmpty {
                        let reason = "Scan stopped. Rescan this location before cleanup."
                        if partial.target == .mac || AIHistory.complete(partial) {
                            partial.warnings.insert(reason, at: 0)
                            partial.coverage.append(AICoverage(path: partial.target.name, state: .limited, detail: reason))
                        }
                        partial.protectItems(reason: reason)
                        record(partial, completed: false)
                    }
                    continue
                }
                switch result {
                case .unavailable(let reason):
                    dockerError = reason
                    discovering = false
                case .list(let containers):
                    discovering = false
                    discovered = true
                    for target in containers.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                        if preferences.isPaused(target) {
                            skippedContainers.append(target)
                        } else {
                            targets.append(target)
                            queued.append(target)
                        }
                    }
                case .report(let report):
                    record(report)
                    if report.target != .mac { activeContainers -= 1 }
                }
                // Bound the number of Docker CLI processes even for a large Compose project.
                while activeContainers < 4, let next = queued.popLast() {
                    activeContainers += 1
                    group.addTask { .report(await docker.scan(next, deep: mode == .deep)) }
                }
            }
        }
    }

    private enum ScanResult: Sendable {
        case list([AITarget]), report(AIReport), unavailable(String)
    }

    func clean(_ reviewed: [AIItem]) {
        guard !busy, !reviewed.isEmpty, reviewed == chosen,
              reviewed.allSatisfy({ indexed[$0.id] == $0 && protection($0) == nil }) else { return }
        removalCount = reviewed.count
        stoppingCleanup = false
        clearSnapshotFocus()
        receipts = []
        let checks = duplicates.checks(removing: reviewed)
        clear()
        task = Task {
            for (index, item) in reviewed.enumerated() {
                if stoppingCleanup {
                    receipts.append(contentsOf: reviewed[index...].map { AIReceipt(item: $0, outcome: .skipped) })
                    break
                }
                do {
                    if item.target == .mac {
                        try await mac.remove(item) {
                            for check in checks[item.id] ?? [] { try check.validate() }
                        }
                    } else {
                        try await docker.remove(item)
                    }
                    receipts.append(AIReceipt(item: item, outcome: .completed))
                } catch {
                    receipts.append(AIReceipt(item: item, outcome: .failed(error.localizedDescription)))
                }
            }
            stoppingCleanup = false
            removalCount = 0
            scanning = true
            await scan()
        }
    }
}
