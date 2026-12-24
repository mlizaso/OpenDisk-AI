import Foundation

struct AIItemSearch {
    let term: String
    private var sources = [AIGroup.ID: Bool]()

    init(_ input: String) {
        term = input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func matches(_ item: AIItem) -> Bool {
        guard !term.isEmpty else { return true }
        // Thousands of transcripts often share a single source. Only the
        // path and explicit project hint need a separate search for every row.
        let id = AIGroup.ID(target: item.target, tool: item.tool, kind: item.kind)
        let source: Bool
        if let match = sources[id] {
            source = match
        } else {
            source = id.tool.localizedCaseInsensitiveContains(term)
                || id.kind.title.localizedCaseInsensitiveContains(term)
                || id.target.name.localizedCaseInsensitiveContains(term)
                || id.target.id.localizedCaseInsensitiveContains(term)
                || id.target.image?.localizedCaseInsensitiveContains(term) == true
            sources[id] = source
        }
        // Inferred project names are already part of the unmodified path.
        return source || item.path.localizedCaseInsensitiveContains(term)
            || item.project?.localizedCaseInsensitiveContains(term) == true
    }
}

struct AICoverageSection: Identifiable {
    enum Filter: String, CaseIterable {
        case all = "All", issues = "Needs attention", excluded = "Excluded"
    }

    let target: AITarget
    let warnings: [String]
    let rows: [AICoverage]
    let itemCount: Int?
    var id: String { target.id }

    init?(target: AITarget, report: AIReport?, filter: Filter, query: String) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty || target.name.localizedCaseInsensitiveContains(term)
            || target.id.localizedCaseInsensitiveContains(term) || target.image?.localizedCaseInsensitiveContains(term) == true
        self.target = target
        itemCount = report?.items.count
        guard let report else {
            guard filter != .excluded, matches else { return nil }
            warnings = []
            rows = []
            return
        }
        if filter == .all && matches {
            warnings = report.warnings
            rows = report.coverage
            return
        }
        warnings = filter == .excluded ? [] : report.warnings.filter { matches || $0.localizedCaseInsensitiveContains(term) }
        rows = report.coverage.filter { row in
            switch filter {
            case .issues where row.state == .checked || row.state == .excluded: return false
            case .excluded where row.state != .excluded: return false
            default: return matches || row.path.localizedCaseInsensitiveContains(term)
                || row.detail.localizedCaseInsensitiveContains(term) || row.state.rawValue.localizedCaseInsensitiveContains(term)
            }
        }
        if rows.isEmpty && warnings.isEmpty { return nil }
    }
}

enum AIResultSort: String, CaseIterable, Codable, Sendable {
    case largest = "Largest first"
    case oldest = "Oldest first"
    case newest = "Newest first"
    case name = "Name"

    func precedes(_ lhs: AIItem, _ rhs: AIItem) -> Bool {
        switch self {
        case .largest where lhs.bytes != rhs.bytes: return lhs.bytes > rhs.bytes
        case .oldest where lhs.modified != rhs.modified: return lhs.modified < rhs.modified
        case .newest where lhs.modified != rhs.modified: return lhs.modified > rhs.modified
        case .name:
            let a = (lhs.path as NSString).lastPathComponent
            let b = (rhs.path as NSString).lastPathComponent
            let order = a.localizedStandardCompare(b)
            if order != .orderedSame { return order == .orderedAscending }
        default: break
        }
        return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
    }

    func precedes(_ lhs: AIGroup, _ rhs: AIGroup) -> Bool {
        // Date-sorted groups lead with the oldest/newest matching item.
        if self == .largest, lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
        if self == .oldest || self == .newest,
           let a = lhs.items.first, let b = rhs.items.first, a.modified != b.modified {
            return precedes(a, b)
        }
        if lhs.id.tool != rhs.id.tool { return lhs.id.tool < rhs.id.tool }
        if lhs.id.kind != rhs.id.kind { return lhs.id.kind.title < rhs.id.kind.title }
        if lhs.id.target.name != rhs.id.target.name { return lhs.id.target.name < rhs.id.target.name }
        return lhs.id.target.id < rhs.id.target.id
    }
}

enum AIResultFocus: Equatable, Sendable {
    case project(String?)
    case tool(String)
    case location(targetID: String, path: Data)
    case unfinished(Set<String>)

    static func location(for target: AITarget, coverage: AICoverage) -> Self? {
        guard coverage.state == .checked || coverage.state == .limited,
              coverage.path.hasPrefix("/") else { return nil }
        var path = target == .mac ? MacAIService.physicalPath(coverage.path) : coverage.path
        while path.hasSuffix("/") && path != "/" { path.removeLast() }
        return .location(targetID: target.id, path: Data(path.utf8))
    }

    var title: String {
        switch self {
        case .project(let name): name ?? "Unassigned"
        case .tool(let name): name
        case .location(_, let path): String(decoding: path, as: UTF8.self)
        case .unfinished: "Unfinished cleanup"
        }
    }

    func includes(_ item: AIItem) -> Bool {
        switch self {
        case .project(let name): return item.projectName == name
        case .tool(let name): return item.tool == name
        case .unfinished(let ids): return ids.contains(item.id)
        case .location(let targetID, let path):
            guard item.target.id == targetID else { return false }
            // Match the exact directory boundary, retaining Linux filename bytes.
            let bytes = (item.target == .mac ? MacAIService.physicalPath(item.path) : item.path).utf8
            guard bytes.starts(with: path) else { return false }
            return path.count == 1 || bytes.count == path.count || bytes.dropFirst(path.count).first == UInt8(ascii: "/")
        }
    }
}

struct AIResults: Sendable {
    let groups: [AIGroup]
    let visibleIDs: Set<String>
    let eligible: [AIGroup.ID: [AIItem]]
    let eligibleBytes: Int64
    let evaluatedAt: Date
    let nextRefresh: Date?

    struct Request: Equatable, Sendable {
        var revision: Int
        var scope: AIScope
        var category: AIKind?
        var focus: AIResultFocus?
        var query: String
        var sort: AIResultSort
        var plan: AIPlan
        var keep: AIKeepRules.Index
        var duplicateLimits: AIDuplicates.SelectionLimits
        var wakeRevision: Int

        @MainActor init(_ workspace: AIWorkspace, wakeRevision: Int = 0) {
            revision = workspace.revision
            scope = workspace.scope
            category = workspace.category
            focus = workspace.focus
            query = workspace.search
            sort = workspace.preferences.sort
            plan = workspace.focus == nil ? workspace.preferences.plan : AIPlan()
            keep = workspace.preferences.keepIndex
            duplicateLimits = workspace.duplicateLimits
            self.wakeRevision = wakeRevision
        }
    }

    static func prepare(items: [AIItem], request: Request, now: Date = .now) async -> Self {
        var nextRefresh: Date?
        var search = AIItemSearch(request.query)
        func empty() -> Self {
            Self(groups: [], visibleIDs: [], eligible: [:], eligibleBytes: 0, evaluatedAt: now, nextRefresh: nil)
        }
        func eligible(_ item: AIItem) -> Bool {
            item.blockedReason(at: now) == nil && !request.keep.protects(item)
                && !request.duplicateLimits.protectedIDs.contains(item.id)
        }
        var candidates = [AIItem]()
        for (index, item) in items.enumerated() {
            if index.isMultiple(of: 256), Task.isCancelled { return empty() }
            guard request.focus?.includes(item) != false,
                  request.category == nil || request.category == item.kind,
                  let match = request.plan.matchingDate(for: item),
                  search.matches(item) else { continue }
            // Only matching rows can enter this view when an age boundary passes.
            if match > now {
                nextRefresh = min(match, nextRefresh ?? match)
                continue
            }
            if item.protection == nil, item.ageEligibleAt > now, !request.keep.protects(item) {
                nextRefresh = min(item.ageEligibleAt, nextRefresh ?? item.ageEligibleAt)
            }
            if !request.plan.eligibleOnly || eligible(item) { candidates.append(item) }
        }
        guard !Task.isCancelled else { return empty() }
        let groups = AIGroup.make(from: candidates, query: "", kind: nil, sort: request.sort)
        guard !Task.isCancelled else { return empty() }
        let available = Dictionary(uniqueKeysWithValues: groups.map {
            ($0.id, request.plan.eligibleOnly ? $0.items : $0.items.filter(eligible))
        })
        let reserved = request.duplicateLimits.reservations(for: available)
        let bulk = reserved.group.isEmpty ? available : available.mapValues { items in
            items.filter { !reserved.group.contains($0.id) }
        }
        var combined = available.values.flatMap { $0 }
        if !reserved.total.isEmpty { combined.removeAll { reserved.total.contains($0.id) } }
        return Self(groups: groups, visibleIDs: Set(groups.lazy.flatMap(\.items).map(\.id)),
                    eligible: bulk, eligibleBytes: combined.totalBytes,
                    evaluatedAt: now, nextRefresh: nextRefresh)
    }
}
