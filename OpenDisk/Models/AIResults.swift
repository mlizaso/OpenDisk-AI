import Foundation

struct AIItemSearch {
    let term: String
    private let macPrefix: String?
    private let words: [String]
    private var sources = [AIGroup.ID: [String]]()

    init(_ input: String) {
        // Terminal and Finder paths may have trailing spaces in the name.
        func isPath(_ text: String) -> Bool { text.hasPrefix("/") || text.hasPrefix("~/") }
        let trimmed = input.trimmingCharacters(in: isPath(input) ? .newlines : .whitespacesAndNewlines)
        let quoted = trimmed.first == "\"" && trimmed.last == "\"" && trimmed.count > 2
        let value = quoted ? String(trimmed.dropFirst().dropLast()) : trimmed
        // Only expand ~/ for Mac item paths. Keep the user's original query
        // in duplicate verification results, including phrase quotes.
        term = trimmed
        macPrefix = value.hasPrefix("~/") ? UserHome.path + value.dropFirst() : nil
        if quoted || isPath(value) {
            words = [value]
        } else {
            words = term.split(whereSeparator: \.isWhitespace).map(String.init)
        }
    }

    mutating func matches(_ item: AIItem, extra: (String) -> Bool = { _ in false }) -> Bool {
        guard !term.isEmpty else { return true }
        if let macPrefix { return item.target == .mac && item.path.hasPrefix(macPrefix) }
        if let path = words.first, words.count == 1, path.hasPrefix("/") {
            if item.path.localizedCaseInsensitiveContains(path) { return true }
            // A Docker image name can contain a path-like substring. A
            // pasted path must match the item's own path, never its image.
            guard item.target == .mac, path.hasPrefix("/private/"),
                  item.path.hasPrefix("/tmp/") || item.path.hasPrefix("/var/") else { return false }
            return MacAIService.physicalPath(item.path).localizedCaseInsensitiveContains(path)
        }
        let id = AIGroup.ID(target: item.target, tool: item.tool, kind: item.kind)
        // Inferred project names are already part of the unmodified path.
        return remaining(for: id).allSatisfy { word in
            item.path.localizedCaseInsensitiveContains(word)
                || item.project?.localizedCaseInsensitiveContains(word) == true || extra(word)
        }
    }

    mutating func matches(_ project: AIProject) -> Bool {
        guard !term.isEmpty else { return true }
        let name = project.id ?? "Unassigned"
        return project.groups.contains { group in
            remaining(for: group.id).allSatisfy { name.localizedCaseInsensitiveContains($0) }
        }
    }

    func matches(project: String?, on target: AITarget) -> Bool {
        let name = project ?? "Unassigned"
        return words.allSatisfy { name.localizedCaseInsensitiveContains($0) || matches(target, word: $0) }
    }

    private func matches(_ target: AITarget, word: String) -> Bool {
        target.name.localizedCaseInsensitiveContains(word)
            || target.id.localizedCaseInsensitiveContains(word)
            || target.image?.localizedCaseInsensitiveContains(word) == true
            || (target != .mac && "Docker".caseInsensitiveCompare(word) == .orderedSame)
    }

    // Thousands of rows may share a source. Check only the remaining words per row.
    private mutating func remaining(for id: AIGroup.ID) -> [String] {
        if let pending = sources[id] { return pending }
        let pending = words.filter { word in
            !(id.tool.localizedCaseInsensitiveContains(word)
              || id.kind.title.localizedCaseInsensitiveContains(word)
              || matches(id.target, word: word))
        }
        sources[id] = pending
        return pending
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

    static func matches(_ target: AITarget, term: String) -> Bool {
        term.isEmpty || target.name.localizedCaseInsensitiveContains(term)
            || target.id.localizedCaseInsensitiveContains(term) || target.image?.localizedCaseInsensitiveContains(term) == true
    }

    init?(target: AITarget, report: AIReport?, filter: Filter, query: String) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = Self.matches(target, term: term)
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
    case folders
    case project(String?)
    case projectSource(String?, AIGroup.ID)
    case tool(String)
    case location(targetID: String, path: Data)
    case unfinished(Set<String>)
    case listedAgain(Set<String>)
    case changes(Set<String>)

    static func location(for target: AITarget, coverage: AICoverage) -> Self? {
        guard coverage.state == .checked || coverage.state == .limited,
              coverage.path.hasPrefix("/") else { return nil }
        var path = target == .mac ? MacAIService.physicalPath(coverage.path) : coverage.path
        while path.hasSuffix("/") && path != "/" { path.removeLast() }
        return .location(targetID: target.id, path: Data(path.utf8))
    }

    var title: String {
        switch self {
        case .folders: "Added folders"
        case .project(let name): name ?? "Unassigned"
        case .projectSource(let name, let source): "\(name ?? "Unassigned") · \(source.tool) · \(source.kind.title)"
        case .tool(let name): name
        case .location(_, let path): String(decoding: path, as: UTF8.self)
        case .unfinished: "Unfinished cleanup"
        case .listedAgain: "Listed again after cleanup"
        case .changes: "Changed files"
        }
    }

    func includes(_ item: AIItem) -> Bool {
        switch self {
        case .folders: return item.target == .mac
        case .project(let name): return item.projectName == name
        case .projectSource(let name, let source):
            return item.target == source.target && item.kind == source.kind && item.tool == source.tool &&
                item.projectName == name
        case .tool(let name): return item.tool == name
        case .unfinished(let ids), .listedAgain(let ids), .changes(let ids): return ids.contains(item.id)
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
    let request: Request
    let groups: [AIGroup]
    let visibleIDs: Set<String>
    let eligible: [AIGroup.ID: [AIItem]]
    let eligibleIDs: [String]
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
            Self(request: request, groups: [], visibleIDs: [], eligible: [:], eligibleIDs: [],
                 eligibleBytes: 0, evaluatedAt: now, nextRefresh: nil)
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
            if let end = request.plan.expiresAt(for: item) {
                guard now < end else { continue }
                nextRefresh = min(end, nextRefresh ?? end)
            }
            if item.protection == nil, item.ageEligibleAt > now, !request.keep.protects(item) {
                nextRefresh = min(item.ageEligibleAt, nextRefresh ?? item.ageEligibleAt)
            }
            switch request.plan.status {
            case .all: break
            case .eligible: guard eligible(item) else { continue }
            case .protected: guard !eligible(item) else { continue }
            case .kept: guard !request.keep.isUnreadable, request.keep.protects(item) else { continue }
            }
            candidates.append(item)
        }
        guard !Task.isCancelled else { return empty() }
        let groups = AIGroup.make(from: candidates, query: "", kind: nil, sort: request.sort)
        guard !Task.isCancelled else { return empty() }
        let available = Dictionary(uniqueKeysWithValues: groups.map { group in
            let selectable: [AIItem] = switch request.plan.status {
            case .eligible: group.items
            case .all: group.items.filter(eligible)
            case .protected, .kept: []
            }
            return (group.id, selectable)
        })
        let reserved = request.duplicateLimits.reservations(for: available)
        let bulk = reserved.group.isEmpty ? available : available.mapValues { items in
            items.filter { !reserved.group.contains($0.id) }
        }
        var combined = available.values.flatMap { $0 }
        if !reserved.total.isEmpty { combined.removeAll { reserved.total.contains($0.id) } }
        return Self(request: request, groups: groups, visibleIDs: Set(groups.lazy.flatMap(\.items).map(\.id)),
                    eligible: bulk, eligibleIDs: combined.map(\.id), eligibleBytes: combined.totalBytes,
                    evaluatedAt: now, nextRefresh: nextRefresh)
    }
}
