import Foundation

struct AIPlan: Codable, Equatable, Sendable {
    enum Profile: String, CaseIterable, Codable {
        case all = "All items", conservative = "Conservative", balanced = "Balanced"
        case inactive = "Inactive workspaces", custom = "Custom"
    }

    var profile = Profile.all
    var days = 0
    var megabytes = 0
    var categories = Set(AIKind.allCases)
    var tool: String?
    var eligibleOnly = false

    // Use the same boundary for filtering and for scheduling the next refresh.
    func matchingDate(for item: AIItem) -> Date? {
        let minimumDays: Int
        switch profile {
        case .all: return .distantPast
        case .conservative:
            guard [.logs, .caches].contains(item.kind) else { return nil }
            minimumDays = 30
        case .balanced:
            switch item.kind {
            case .logs, .caches: minimumDays = 7
            case .scratch, .sessions: minimumDays = 30
            default: return nil
            }
        case .inactive:
            guard [.scratch, .sessions].contains(item.kind) else { return nil }
            minimumDays = 30
        case .custom:
            guard item.bytes / 1_000_000 >= Int64(megabytes), categories.contains(item.kind),
                  tool == nil || item.tool == tool else { return nil }
            minimumDays = days
        }
        return minimumDays > 0 ? item.modified.addingTimeInterval(Double(minimumDays) * 86_400) : .distantPast
    }

    func matches(_ item: AIItem, now: Date = .now) -> Bool {
        guard let date = matchingDate(for: item) else { return false }
        return now >= date
    }
}

struct AIKeepRules: Codable, Equatable, Sendable {
    struct Location: Codable, Hashable, Identifiable {
        let targetID: String
        let name: String
        let path: String
        var id: String { targetID + ":" + path }
        init(_ item: AIItem) {
            targetID = item.target.id
            name = item.target.name
            path = item.path
        }
    }

    var projects = Set<String>() {
        didSet {
            for removed in oldValue.subtracting(projects) { scratchPaths?[removed] = nil }
        }
    }
    var locations = Set<Location>()
    // Older saved rules contain only projects and locations.
    private(set) var scratchPaths: [String: Set<Location>]?

    mutating func rememberScratch(in items: [AIItem]) {
        guard !projects.isEmpty else { return }
        for item in items where item.kind == .scratch {
            guard let project = item.projectName, projects.contains(project) else { continue }
            // A second worktree can erase the project hint on a later scan.
            if scratchPaths == nil { scratchPaths = [:] }
            scratchPaths?[project, default: []].insert(Location(item))
        }
    }

    func protects(_ item: AIItem) -> Bool {
        if !projects.isEmpty, let project = item.projectName, projects.contains(project) { return true }
        guard !locations.isEmpty || scratchPaths?.isEmpty == false else { return false }
        // A larger item may subsume a previously listed path after a scan rule changes.
        func normalized(_ path: String) -> String {
            guard item.target == .mac else { return path }
            let lower = path.lowercased()
            return lower.hasPrefix("/tmp/") || lower.hasPrefix("/var/") ? "/private" + lower : lower
        }
        let candidate = normalized(item.path)
        func overlaps(_ location: Location) -> Bool {
            guard location.targetID == item.target.id else { return false }
            let kept = normalized(location.path)
            return candidate == kept || candidate.hasPrefix(kept + "/") || kept.hasPrefix(candidate + "/")
        }
        return locations.contains(where: overlaps) || scratchPaths?.values.contains {
            $0.contains(where: overlaps)
        } == true
    }
}

extension AIItem {
    // A name is a grouping hint only. It never changes scan or removal scope.
    var projectName: String? {
        if let project, !project.isEmpty { return project }
        let parts = path.split(separator: "/")
        if let index = parts.firstIndex(of: ".claude"), index + 3 < parts.count,
           parts[index + 1] == "projects" {
            return String(parts[index + 2])
        }
        if let index = parts.lastIndex(where: { [".codex", ".claude", ".aider", ".continue", ".cursor"].contains($0) }),
           index > 0, parts[index - 1] != "root", !(index == 2 && ["Users", "home"].contains(parts[0])) {
            return String(parts[index - 1])
        }
        if kind == .scratch, let index = parts.lastIndex(of: "apptec-agent"), index + 1 < parts.count {
            return String(parts[index + 1])
        }
        if kind == .scratch, let index = parts.lastIndex(of: "worktrees"), index + 1 < parts.count {
            return String(parts[index + 1])
        }
        if kind == .scratch, parts.last == "scratch", parts.count > 1 {
            return String(parts[parts.count - 2])
        }
        return nil
    }

    var matchExplanation: String {
        if let discovery { return discovery }
        if let rule = (AIRule.homeRules + AIRule.macRules + AIRule.temporaryRules).first(where: {
            $0.tool == tool && $0.kind == kind && (path + "/").contains("/" + $0.relativePath + "/")
        }) {
            return "\(tool) · matched \(rule.relativePath)"
        }
        return "\(tool) · \(kind.title) · recognized name or workspace layout"
    }
}

struct AIProject: Identifiable {
    let id: String?
    let groups: [AIGroup]
    let bytes: Int64
    let latest: Date

    static func make(from items: [AIItem]) -> [Self] {
        let sizes = AIAllocation(items)
        return Dictionary(grouping: items, by: \.projectName).map { name, rows in
            Self(id: name, groups: AIGroup.make(from: rows, query: "", kind: nil, allocation: sizes),
                 bytes: sizes.total(rows), latest: rows.map(\.modified).max() ?? .distantPast)
        }.sorted { $0.bytes > $1.bytes }
    }
}
