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

struct AIGroup: Identifiable {
    struct ID: Hashable {
        let target: AITarget
        let tool: String
        let kind: AIKind
    }

    let id: ID
    let items: [AIItem]
    let bytes: Int64

    static func make(from items: [AIItem], query: String, kind: AIKind?) -> [Self] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = items.filter { item in
            (kind == nil || item.kind == kind) &&
            (search.isEmpty || [item.tool, item.target.name, item.path, item.kind.title].contains {
                $0.localizedCaseInsensitiveContains(search)
            })
        }
        let groups = Dictionary(grouping: filtered) { ID(target: $0.target, tool: $0.tool, kind: $0.kind) }
        return groups.map { key, values in
            AIGroup(id: key, items: values.sorted {
                $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes
            }, bytes: values.totalBytes)
        }.sorted { $0.bytes == $1.bytes ? $0.id.tool < $1.id.tool : $0.bytes > $1.bytes }
    }
}

extension Array where Element == AIItem {
    var totalBytes: Int64 {
        reduce(0) { sum, item in
            let (value, overflow) = sum.addingReportingOverflow(item.bytes)
            return overflow ? Int64.max : value
        }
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

    init(mac: MacAIService = MacAIService(), docker: DockerAIService = DockerAIService()) {
        self.mac = mac
        self.docker = docker
    }

    private(set) var targets: [AITarget] = [.mac]
    private(set) var reports: [AITarget: AIReport] = [:]
    private(set) var dockerError: String?
    private(set) var discovering = false
    private(set) var lastScan: Date?
    private(set) var cancelled = false
    private(set) var selection: [String: AIItem] = [:]
    private(set) var receipts: [AIReceipt] = []
    private(set) var removalCount = 0
    private(set) var scanning = false
    private(set) var deepScan = false
    private(set) var foldersChecked = 0
    private var task: Task<Void, Never>?
    var scope = AIScope.all

    var busy: Bool { scanning || removalCount > 0 }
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

    func select(_ items: [AIItem], enabled: Bool) {
        guard !busy else { return }
        let scanned = Set(reports.values.flatMap(\.items))
        for item in items where item.blockedReason == nil && scanned.contains(item) {
            selection[item.id] = enabled ? item : nil
        }
    }

    func clear() { selection.removeAll() }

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

    private func scan() async {
        defer {
            scanning = false
            discovering = false
            cancelled = Task.isCancelled
            if !cancelled { lastScan = .now }
            if case .target(let target) = scope, !targets.contains(target) { scope = .all }
            task = nil
        }
        reports = [:]
        foldersChecked = 0
        targets = [.mac]
        dockerError = nil
        discovering = true
        cancelled = false
        let mac = self.mac
        let docker = self.docker
        let deep = deepScan
        await withTaskGroup(of: ScanResult.self) { group in
            group.addTask {
                .report(await mac.scan(deep: deep) { count in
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
                    targets += containers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    queued = containers
                case .report(let report):
                    reports[report.target] = report
                    if report.target != .mac { activeContainers -= 1 }
                }
                // Bound the number of Docker CLI processes even for a large Compose project.
                while activeContainers < 4, let next = queued.popLast() {
                    activeContainers += 1
                    group.addTask { .report(await docker.scan(next)) }
                }
            }
        }
    }

    private enum ScanResult: Sendable {
        case list([AITarget]), report(AIReport), unavailable(String)
    }

    func clean(_ reviewed: [AIItem]) {
        guard !busy, !reviewed.isEmpty, reviewed == chosen else { return }
        removalCount = reviewed.count
        receipts = []
        clear()
        task = Task {
            for item in reviewed {
                do {
                    if item.target == .mac {
                        try await mac.remove(item)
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
