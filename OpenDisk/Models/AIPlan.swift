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

    func matches(_ item: AIItem, now: Date = .now) -> Bool {
        let age = now.timeIntervalSince(item.modified) / 86_400
        switch profile {
        case .all: return true
        case .conservative: return [.logs, .caches].contains(item.kind) && age >= 30
        case .balanced:
            return ([.logs, .caches].contains(item.kind) && age >= 7)
                || ([.scratch, .sessions].contains(item.kind) && age >= 30)
        case .inactive: return [.scratch, .sessions].contains(item.kind) && age >= 30
        case .custom:
            return (days <= 0 || age >= Double(days)) && item.bytes / 1_000_000 >= Int64(megabytes)
                && categories.contains(item.kind) && (tool == nil || item.tool == tool)
        }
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

    var projects = Set<String>()
    var locations = Set<Location>()

    func protects(_ item: AIItem) -> Bool {
        if !projects.isEmpty, let project = item.projectName, projects.contains(project) { return true }
        guard !locations.isEmpty else { return false }
        // A larger item may subsume a previously listed path after a scan rule changes.
        func normalized(_ path: String) -> String {
            guard item.target == .mac else { return path }
            let lower = path.lowercased()
            return lower.hasPrefix("/tmp/") || lower.hasPrefix("/var/") ? "/private" + lower : lower
        }
        let candidate = normalized(item.path)
        return locations.contains { location in
            guard location.targetID == item.target.id else { return false }
            let kept = normalized(location.path)
            return candidate == kept || candidate.hasPrefix(kept + "/") || kept.hasPrefix(candidate + "/")
        }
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
        Dictionary(grouping: items, by: \.projectName).map { name, rows in
            Self(id: name, groups: AIGroup.make(from: rows, query: "", kind: nil),
                 bytes: rows.totalBytes, latest: rows.map(\.modified).max() ?? .distantPast)
        }.sorted { $0.bytes > $1.bytes }
    }
}
