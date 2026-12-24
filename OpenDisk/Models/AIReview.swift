import Foundation

struct AIPlatformTotals {
    let localCount: Int
    let localBytes: Int64
    let dockerCount: Int
    let dockerBytes: Int64
    var count: Int { localCount + dockerCount }
    var bytes: Int64 { localBytes + min(Int64.max - localBytes, dockerBytes) }

    init(_ items: [AIItem]) {
        let local = items.filter { $0.target == .mac }
        let docker = items.filter { $0.target != .mac }
        localCount = local.count
        localBytes = local.totalBytes
        dockerCount = docker.count
        dockerBytes = docker.totalBytes
    }
}

struct AIReview {
    struct Matches {
        let shown: [AIItem]
        let hiddenSelected: Int
        let shownSelectedIDs: Set<String>
    }

    let original: [AIItem]
    let excluded: Set<String>
    let selected: [AIItem]
    let totals: AIPlatformTotals
    let counts: [AIKind: Int]
    var kinds: [AIKind] { AIKind.allCases.filter { counts[$0] != nil } }

    // Changing a search must never change the cleanup or repeat allocation
    // accounting for a large selection. Only explicit exclusions update it.
    init(original: [AIItem], excluded: Set<String> = []) {
        self.original = original
        self.excluded = excluded
        selected = excluded.isEmpty ? original : original.filter { !excluded.contains($0.id) }
        totals = AIPlatformTotals(selected)
        counts = selected.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 }
    }

    mutating func include(_ enabled: Bool, ids: Set<String>) {
        let next = enabled ? excluded.subtracting(ids) : excluded.union(ids)
        self = AIReview(original: original, excluded: next)
    }

    mutating func exclude(_ kind: AIKind) {
        guard counts[kind] != nil else { return }
        include(false, ids: Set(selected.lazy.filter { $0.kind == kind }.map(\.id)))
    }

    func matches(_ query: String) -> Matches {
        var search = AIItemSearch(query)
        let shown = search.term.isEmpty ? original : original.filter { search.matches($0) }
        let visible = Set(shown.map(\.id)).subtracting(excluded)
        return Matches(shown: shown, hiddenSelected: selected.count - visible.count, shownSelectedIDs: visible)
    }
}

struct AIReceipt: Sendable {
    enum Outcome: Equatable, Sendable {
        case completed, skipped, failed(String)
    }

    let item: AIItem
    let outcome: Outcome

    var failure: String? {
        if case .failed(let message) = outcome { return message }
        return nil
    }

    var status: String {
        switch outcome {
        case .completed: item.target == .mac ? "Moved to Trash" : "Deleted permanently"
        case .skipped: "Skipped after stopping cleanup"
        case .failed(let message): message
        }
    }

    struct Summary {
        let completed: AIPlatformTotals
        let failures: Int
        let skipped: Int

        init(_ receipts: [AIReceipt]) {
            completed = AIPlatformTotals(receipts.filter { $0.outcome == .completed }.map(\.item))
            failures = receipts.filter { $0.failure != nil }.count
            skipped = receipts.count - completed.count - failures
        }
    }
}
