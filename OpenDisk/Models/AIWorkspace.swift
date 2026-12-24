import Foundation
import Observation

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

    static func make(from items: [AIItem], query: String, kind: AIKind?, allocation: AIAllocation? = nil) -> [Self] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = items.filter { item in
            (kind == nil || item.kind == kind) &&
            (search.isEmpty || [item.tool, item.target.name, item.path, item.kind.title, item.projectName ?? ""].contains {
                $0.localizedCaseInsensitiveContains(search)
            })
        }
        let groups = Dictionary(grouping: filtered) { ID(target: $0.target, tool: $0.tool, kind: $0.kind) }
        let sizes = allocation ?? AIAllocation(filtered)
        return groups.map { key, values in
            AIGroup(id: key, items: values.sorted {
                $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes
            }, bytes: sizes.total(values))
        }.sorted { $0.bytes == $1.bytes ? $0.id.tool < $1.id.tool : $0.bytes > $1.bytes }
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

struct AIReceipt {
    let item: AIItem
    let failure: String?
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
    private(set) var reports: [AITarget: AIReport] = [:]
    private(set) var dockerError: String?
    private(set) var discovering = false
    private(set) var discovered = false
    private(set) var retrying: AITarget?
    private(set) var checkedAt: [AITarget: Date] = [:]
    private(set) var scanRoots: [String] = []
    private(set) var revision = 0
    private(set) var growthNotice: String?
    @ObservationIgnored private var indexed: [String: AIItem] = [:]
    private(set) var lastScan: Date?
    private(set) var cancelled = false
    @ObservationIgnored private var duplicates = AIDuplicates.Safeguards()
    private(set) var protectedDuplicateIDs = Set<String>()
    private(set) var selection: [String: AIItem] = [:] {
        didSet { protectedDuplicateIDs = duplicates.protectedIDs(in: selection) }
    }
    private(set) var receipts: [AIReceipt] = []
    private(set) var removalCount = 0
    private(set) var scanning = false
    private(set) var deepScan = false
    private(set) var foldersChecked = 0
    private var task: Task<Void, Never>?
    var scope = AIScope.all
    var projectFilter: String?
    var panel: AIPanel?
    var search = ""
    var category: AIKind?

    var dockerStatus: String {
        if discovering { return "Finding containers…" }
        if dockerError != nil { return "Docker unavailable" }
        if !discovered { return "Docker not checked" }
        let count = targets.count - 1
        return count == 0 ? "No running containers" : (count == 1 ? "1 container" : "\(count) containers")
    }

    var busy: Bool { scanning || removalCount > 0 }
    var allItems: [AIItem] { targets.flatMap { reports[$0]?.items ?? [] } }
    var visibleItems: [AIItem] {
        targets.filter(scope.includes).flatMap { reports[$0]?.items ?? [] }
    }
    var visibleWarning: String? {
        if scope == .all { return notices.first }
        return targets.filter(scope.includes).compactMap { reports[$0]?.warnings.first }.first
    }
    var chosen: [AIItem] {
        selection.values.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
    var notices: [String] {
        var result = dockerError.map { ["Docker • " + $0] } ?? []
        for target in targets {
            result += reports[target]?.warnings.map { target.name + " • " + $0 } ?? []
        }
        if cancelled { result.insert("Scan stopped. Results cover only completed locations.", at: 0) }
        return result
    }

    func protection(_ item: AIItem, at now: Date = .now) -> String? {
        if preferences.keep.protects(item) { return "Always keep" }
        if protectedDuplicateIDs.contains(item.id) { return "Keep one verified copy" }
        return item.blockedReason(at: now)
    }

    func registerVerified(_ result: AIDuplicates.Result) -> Bool {
        guard !busy, result.groups.allSatisfy({ group in
            group.items.allSatisfy { indexed[$0.id] == $0 }
        }) else { return false }
        duplicates.register(result)
        var proposed = selection
        duplicates.preserveOne(in: &proposed, previous: selection)
        selection = proposed
        return true
    }

    func updateKeep(_ edit: (inout AIKeepRules) -> Void) {
        guard !busy else { return }
        var rules = preferences.keep
        edit(&rules)
        if !rules.projects.isSubset(of: preferences.keep.projects) {
            rules.rememberScratch(in: allItems)
        }
        preferences.setKeep(rules)
        selection = selection.filter { !rules.protects($0.value) }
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

    func cleanSubset(_ reviewed: [AIItem], from original: [AIItem]) {
        guard !busy, !reviewed.isEmpty, original == chosen else { return }
        let included = Set(reviewed.map(\.id))
        guard original.filter({ included.contains($0.id) }) == reviewed else { return }
        selection = selection.filter { included.contains($0.key) }
        clean(reviewed)
    }

    func start(deep: Bool = false) {
        guard !busy else { return }
        deepScan = deep
        scanning = true
        clear()
        task = Task { await scan() }
    }

    func stop() {
        if scanning { task?.cancel() }
    }

    func retry(_ target: AITarget) {
        guard !busy, target != .mac, targets.contains(target) else { return }
        retrying = target
        scanning = true
        task = Task {
            let result = await docker.scan(target, deep: deepScan)
            if !Task.isCancelled {
                let previouslyChosen = selection.values.filter { $0.target == target }
                for item in reports[target]?.items ?? [] { indexed[item.id] = nil }
                record(result)
                for item in previouslyChosen where indexed[item.id] != item || protection(item) != nil {
                    selection[item.id] = nil
                }
                finishHistory([target])
            } else {
                finishHistory([])
            }
            scanning = false
            retrying = nil
            task = nil
        }
    }

    private func record(_ report: AIReport) {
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
        return AIHistory.key(for: target, deep: deepScan, roots: scanRoots, excluded: excluded)
    }

    private func finishHistory(_ completed: [AITarget]) {
        growthNotice = nil
        guard preferences.trackHistory else { return }
        var history = preferences.history
        history.prune()
        var growth: Int64 = 0
        for target in completed {
            guard let report = reports[target], let time = checkedAt[target],
                  let delta = history.record(report, key: historyKey(target), time: time) else { continue }
            if delta > 0 { growth += min(Int64.max - growth, delta) }
        }
        preferences.history = history
        if preferences.notify && growth > 0 && growth / 1_000_000 >= preferences.thresholdMB {
            let message = "Growing locations added \(ByteFormatter.formatFileSize(growth)) since their previous scans."
            growthNotice = message
            Task { await AIGrowthAlerts.post(message) }
        }
    }

    private func scan() async {
        defer {
            scanning = false
            discovering = false
            cancelled = Task.isCancelled
            if !cancelled {
                lastScan = .now
                finishHistory(targets)
            } else {
                finishHistory([])
            }
            if case .target(let target) = scope, !targets.contains(target) { scope = .all }
            task = nil
        }
        reports = [:]
        duplicates = AIDuplicates.Safeguards()
        checkedAt = [:]
        indexed.removeAll(keepingCapacity: true)
        revision += 1
        discovered = false
        foldersChecked = 0
        targets = [.mac]
        dockerError = nil
        discovering = true
        cancelled = false
        let mac = self.mac
        let docker = self.docker
        let deep = deepScan
        let roots = preferences.roots
        scanRoots = roots
        await withTaskGroup(of: ScanResult.self) { group in
            group.addTask {
                .report(await mac.scan(deep: deep, additionalRoots: roots) { count in
                    Task { @MainActor in
                        if self.scanning && self.deepScan && self.reports[.mac] == nil {
                            self.foldersChecked = count
                        }
                    }
                })
            }
            group.addTask {
                do { return .list(try await docker.containers()) }
                catch { return .unavailable(error.localizedDescription) }
            }
            var queued = [AITarget]()
            var activeContainers = 0
            while let result = await group.next() {
                guard !Task.isCancelled else { return }
                switch result {
                case .unavailable(let reason):
                    dockerError = reason
                    discovering = false
                case .list(let containers):
                    discovering = false
                    discovered = true
                    targets += containers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    queued = containers
                case .report(let report):
                    record(report)
                    if report.target != .mac { activeContainers -= 1 }
                }
                // Bound the number of Docker CLI processes even for a large Compose project.
                while activeContainers < 4, let next = queued.popLast() {
                    activeContainers += 1
                    group.addTask { .report(await docker.scan(next, deep: deep)) }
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
        receipts = []
        let checks = duplicates.checks(removing: reviewed)
        clear()
        task = Task {
            for item in reviewed {
                do {
                    if item.target == .mac {
                        try await mac.remove(item) {
                            for check in checks[item.id] ?? [] { try check.validate() }
                        }
                    } else {
                        try await docker.remove(item)
                    }
                    receipts.append(AIReceipt(item: item, failure: nil))
                } catch {
                    receipts.append(AIReceipt(item: item, failure: error.localizedDescription))
                }
            }
            removalCount = 0
            scanning = true
            await scan()
        }
    }
}
