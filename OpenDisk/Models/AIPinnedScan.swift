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
    let deep: Bool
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
    }

    struct Result: Sendable {
        var compared = 0
        var waiting = 0
        var unavailable: [String] = []
        var rows: [Row] = []

        func matching(_ change: Change?, query: String) -> [Row] {
            var search = AIItemSearch(query)
            if change == nil && search.term.isEmpty { return rows }
            return rows.filter { (change == nil || $0.change == change) && search.matches($0.item) }
        }
    }

    func compare(with current: [Location]) async throws -> Result {
        var result = Result()
        for old in locations {
            try Task.checkCancellation()
            // A container can be renamed. A reused name never identifies the
            // original container, and an offline target is not an empty tree.
            guard let latest = current.first(where: { $0.target.id == old.target.id && $0.scope == old.scope }) else {
                result.unavailable.append(old.target.name)
                continue
            }
            guard latest.checked > old.checked else {
                result.waiting += 1
                continue
            }
            result.compared += 1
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
        result.rows.sort {
            let lhs = $0.delta.magnitude
            let rhs = $1.delta.magnitude
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        return result
    }
}
