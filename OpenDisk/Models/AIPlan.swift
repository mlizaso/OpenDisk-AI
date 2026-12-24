import Foundation

struct AIPlan: Codable, Equatable, Sendable {
    enum Profile: String, CaseIterable, Codable {
        case all = "All items", conservative = "Conservative", balanced = "Balanced"
        case inactive = "Inactive workspaces", recent = "Recent activity", custom = "Custom"
    }

    enum RecentPeriod: Int, CaseIterable, Codable, Sendable {
        case day = 1, week = 7, month = 30

        var label: String { self == .day ? "24 hours" : "\(rawValue) days" }
    }

    enum Status: String, CaseIterable, Codable {
        case all = "All statuses"
        case eligible = "Eligible"
        case protected = "Protected"
        case kept = "Always keep"
    }

    var profile = Profile.all
    var days = 0
    var megabytes = 0
    var categories = Set(AIKind.allCases)
    var tool: String?
    var status = Status.all
    var recentPeriod = RecentPeriod.week

    var filterTitle: String {
        if profile == .recent { return "Last \(recentPeriod.label)" }
        if profile != .all { return profile.rawValue }
        return status == .all ? "Filters" : status.rawValue
    }

    // Use the same boundary for filtering and for scheduling the next refresh.
    func matchingDate(for item: AIItem) -> Date? {
        let minimumDays: Int
        switch profile {
        case .all: return .distantPast
        case .recent: return item.modified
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

    func expiresAt(for item: AIItem) -> Date? {
        guard profile == .recent else { return nil }
        return item.modified.addingTimeInterval(Double(recentPeriod.rawValue) * 86_400)
    }

    func matches(_ item: AIItem, now: Date = .now) -> Bool {
        guard let date = matchingDate(for: item) else { return false }
        if let end = expiresAt(for: item), now >= end { return false }
        return now >= date
    }
}

extension AIPlan {
    private enum Legacy: CodingKey { case eligibleOnly }

    // Older saved filters and the live plan have the same Boolean flag.
    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        profile = try data.decode(Profile.self, forKey: .profile)
        days = try data.decode(Int.self, forKey: .days)
        megabytes = try data.decode(Int.self, forKey: .megabytes)
        categories = try data.decode(Set<AIKind>.self, forKey: .categories)
        tool = try data.decodeIfPresent(String.self, forKey: .tool)
        recentPeriod = try data.decodeIfPresent(RecentPeriod.self, forKey: .recentPeriod) ?? .week
        if let saved = try data.decodeIfPresent(Status.self, forKey: .status) {
            status = saved
        } else {
            let legacy = try decoder.container(keyedBy: Legacy.self)
            status = try legacy.decode(Bool.self, forKey: .eligibleOnly) ? .eligible : .all
        }
    }
}

struct AIKeepRules: Codable, Equatable, Sendable {
    // A failed read is different from a first launch. Never persist the fallback
    // or treat the affected files as eligible while saved rules cannot be read.
    private enum CodingKeys: CodingKey { case projects, locations, scratchPaths }
    private(set) var isUnreadable = false
    static let unreadable = Self(isUnreadable: true)

    // Linux permits different names with canonically equivalent Unicode.
    // Keep the saved path as a string and use its bytes only for matching.
    private enum PathKey: Hashable, Sendable {
        case mac(String)
        case container(Data)

        init(_ path: String, target: String) {
            self = target == AITarget.mac.id ? .mac(path) : .container(Data(path.utf8))
        }

        // Compare complete components, including the root slash. Reuse the
        // container bytes for each prefix without resolving the path on disk.
        func containsPrefix(where matches: (Self) -> Bool) -> Bool {
            switch self {
            case .mac(let path):
                let bytes = path.utf8
                for slash in bytes.indices where bytes[slash] == UInt8(ascii: "/") {
                    if matches(.mac(String(decoding: bytes[...slash], as: UTF8.self))) { return true }
                }
            case .container(let bytes):
                for slash in bytes.indices where bytes[slash] == UInt8(ascii: "/") {
                    if matches(.container(bytes[...slash])) { return true }
                }
            }
            return false
        }
    }

    struct Location: Codable, Hashable, Identifiable {
        let targetID: String
        let name: String
        let path: String
        private var key: PathKey { PathKey(path, target: targetID) }
        var id: String {
            switch key {
            case .mac(let path): targetID + ":" + path
            case .container(let bytes): targetID + ":" + bytes.base64EncodedString()
            }
        }

        // A Docker rename changes the display label, not the protected
        // location. Keep a single removable rule for each target and path.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.targetID == rhs.targetID && lhs.key == rhs.key
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(targetID)
            hasher.combine(key)
        }

        var valid: Bool {
            !targetID.isEmpty && path.hasPrefix("/") && !path.utf8.contains(0)
                && !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
        }
        init(_ item: AIItem) {
            self.init(target: item.target, path: item.path)
        }

        init(target: AITarget, path: String) {
            targetID = target.id
            name = target.name
            self.path = path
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

    var valid: Bool {
        !isUnreadable && locations.allSatisfy(\.valid) &&
            (scratchPaths?.values.allSatisfy { $0.allSatisfy(\.valid) } ?? true)
    }

    mutating func rememberScratch(in items: [AIItem]) {
        guard !projects.isEmpty else { return }
        for item in items where item.kind == .scratch {
            guard let project = item.projectName, projects.contains(project) else { continue }
            // A second worktree can erase the project hint on a later scan.
            if scratchPaths == nil { scratchPaths = [:] }
            scratchPaths?[project, default: []].insert(Location(item))
        }
    }

    // Build once per edit, rather than comparing every scan row with every
    // remembered scratch path. A larger item may itself contain a kept file.
    struct Index: Equatable, Sendable {
        private struct Paths: Equatable, Sendable {
            var kept = Set<PathKey>()
            var parents = Set<PathKey>()
        }
        private var paths = [String: Paths]()
        private let projects: Set<String>
        let isUnreadable: Bool

        init(_ rules: AIKeepRules) {
            projects = rules.projects
            isUnreadable = rules.isUnreadable
            for location in rules.locations { add(location) }
            if let scratch = rules.scratchPaths {
                for locations in scratch.values {
                    for location in locations { add(location) }
                }
            }
        }

        private static func normalized(_ path: String, target: String) -> String {
            guard target == AITarget.mac.id else { return path }
            let data = "/system/volumes/data"
            var lower = path.lowercased()
            if lower == data { return "/" }
            if lower.hasPrefix(data + "/") { lower.removeFirst(data.count) }
            return MacAIService.physicalPath(lower)
        }

        private mutating func add(_ location: Location) {
            let id = location.targetID
            let path = Self.normalized(location.path, target: id).directoryPrefix
            let key = PathKey(path, target: id)
            guard paths[id, default: Paths()].kept.insert(key).inserted else { return }
            _ = key.containsPrefix { prefix in
                if prefix != key { paths[id, default: Paths()].parents.insert(prefix) }
                return false
            }
        }

        func protects(_ item: AIItem) -> Bool {
            if isUnreadable { return true }
            if !projects.isEmpty, let name = item.projectName, projects.contains(name) { return true }
            guard let location = paths[item.target.id] else { return false }
            let path = Self.normalized(item.path, target: item.target.id).directoryPrefix
            let key = PathKey(path, target: item.target.id)
            return location.parents.contains(key) || key.containsPrefix(where: location.kept.contains)
        }
    }

    func protects(_ item: AIItem) -> Bool { Index(self).protects(item) }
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
        let platformRules = target == .mac ? AIRule.macRules : AIRule.linuxRules
        if let rule = (AIRule.homeRules + platformRules + AIRule.projectRules + AIRule.temporaryRules).first(where: {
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
        }.sorted {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            if $0.id == nil { return false }
            if $1.id == nil { return true }
            return ($0.id ?? "") < ($1.id ?? "")
        }
    }
}
