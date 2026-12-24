import Foundation

// Explicitly pinned, in-memory inventory. Share the immutable scan arrays
// until a comparison is requested. Never include them in saved history.
struct AIPinnedScan: Sendable {
    struct Location: Sendable {
        let target: AITarget
        let scope: String
        let checked: Date
        let items: [AIItem]
    }

    let id = UUID()
    let pinnedAt = Date()
    let mode: AIScanMode
    let locations: [Location]

    enum Change: String, CaseIterable, Sendable {
        case added = "New"
        case larger = "Larger"
        case smaller = "Smaller"
        case missing = "No longer listed"
    }

    struct Row: Identifiable, Sendable {
        let item: AIItem
        let change: Change
        let delta: Int64
        var id: String { item.id }
        var current: Bool { change != .missing }
        var before: Int64? {
            switch change {
            case .added: nil
            case .missing: item.bytes
            case .larger, .smaller: item.bytes - delta
            }
        }
    }

    struct Project: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let target: String
            let name: String?
        }
        let target: AITarget
        let name: String?
        let before: Int64?
        let after: Int64?
        var id: ID { ID(target: target.id, name: name) }
        var delta: Int64 { (after ?? 0) - (before ?? 0) }
        var change: Change {
            if before == nil { return .added }
            if after == nil { return .missing }
            return delta > 0 ? .larger : .smaller
        }
    }

    struct Result: Sendable {
        var compared = 0
        var waiting = 0
        var unavailable: [String] = []
        var rows: [Row] = []
        var projects: [Project] = []
        var beforeBytes: Int64 = 0
        var afterBytes: Int64 = 0
        var netBytes: Int64 { afterBytes - beforeBytes }

        func matching(_ change: Change?, query: String) -> [Row] {
            var search = AIItemSearch(query)
            if change == nil && search.term.isEmpty { return rows }
            return rows.filter { (change == nil || $0.change == change) && search.matches($0.item) }
        }

        func matchingProjects(_ change: Change?, query: String) -> [Project] {
            let search = AIItemSearch(query)
            if change == nil && search.term.isEmpty { return projects }
            return projects.filter {
                (change == nil || $0.change == change) && search.matches(project: $0.name, on: $0.target)
            }
        }
    }

    // Assign a shared allocation to one path across the whole location,
    // just as the Projects panel does. Never join projects across targets.
    private static func totals(_ items: [AIItem]) throws -> [String?: Int64] {
        var totals = [String?: Int64]()
        let sizes = AIAllocation(items)
        for (index, item) in items.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            let name = item.projectName
            let current = totals[name, default: 0]
            totals[name] = current + min(Int64.max - current, sizes.bytes(for: item))
        }
        return totals
    }

    func compare(with current: [Location], byProject: Bool = false) async throws -> Result {
        var result = Result()
        let byID = Dictionary(current.map { ($0.target.id, $0) }, uniquingKeysWith: { first, _ in first })
        for old in locations {
            try Task.checkCancellation()
            // A container can be renamed. A reused name never identifies the
            // original container, and an offline target is not an empty tree.
            guard let latest = byID[old.target.id], latest.scope == old.scope else {
                result.unavailable.append(old.target.name)
                continue
            }
            guard latest.checked > old.checked else {
                result.waiting += 1
                continue
            }
            result.compared += 1
            // Compare whole locations. Summing path deltas would count a
            // second link to a previously measured file as new disk usage.
            if byProject {
                let before = try Self.totals(old.items)
                let after = try Self.totals(latest.items)
                for name in Set(before.keys).union(after.keys) {
                    result.beforeBytes += min(Int64.max - result.beforeBytes, before[name] ?? 0)
                    result.afterBytes += min(Int64.max - result.afterBytes, after[name] ?? 0)
                    if before[name] == after[name] { continue }
                    result.projects.append(Project(target: latest.target, name: name,
                                                   before: before[name], after: after[name]))
                }
                continue
            }
            result.beforeBytes += min(Int64.max - result.beforeBytes, old.items.totalBytes)
            result.afterBytes += min(Int64.max - result.afterBytes, latest.items.totalBytes)
            var previous = [String: Int]()
            previous.reserveCapacity(old.items.count)
            for (index, item) in old.items.enumerated() {
                if index.isMultiple(of: 512) { try Task.checkCancellation() }
                previous[item.id] = index
            }
            for (index, item) in latest.items.enumerated() {
                if index.isMultiple(of: 512) { try Task.checkCancellation() }
                guard let position = previous.removeValue(forKey: item.id) else {
                    result.rows.append(Row(item: item, change: .added, delta: item.bytes))
                    continue
                }
                // Use each path's measured allocation, not its share of the
                // total. A different hard-link owner is not a size change.
                let delta = item.bytes - old.items[position].bytes
                if delta != 0 {
                    result.rows.append(Row(item: item, change: delta > 0 ? .larger : .smaller, delta: delta))
                }
            }
            for position in previous.values {
                let item = old.items[position]
                result.rows.append(Row(item: item, change: .missing, delta: -item.bytes))
            }
        }
        try Task.checkCancellation()
        result.projects.sort {
            if $0.delta.magnitude != $1.delta.magnitude { return $0.delta.magnitude > $1.delta.magnitude }
            if $0.target.id != $1.target.id { return $0.target.id < $1.target.id }
            return ($0.name ?? "") < ($1.name ?? "")
        }
        result.rows.sort {
            let lhs = $0.delta.magnitude
            let rhs = $1.delta.magnitude
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        return result
    }
}
