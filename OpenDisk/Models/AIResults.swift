import Foundation

struct AIResults: Sendable {
    let groups: [AIGroup]
    let visibleIDs: Set<String>
    let eligible: [AIGroup.ID: [AIItem]]
    let eligibleBytes: Int64

    struct Request: Equatable, Sendable {
        var revision: Int
        var scope: AIScope
        var category: AIKind?
        var project: String?
        var query: String
        var plan: AIPlan
        var keep: AIKeepRules

        @MainActor init(_ workspace: AIWorkspace) {
            revision = workspace.revision
            scope = workspace.scope
            category = workspace.category
            project = workspace.projectFilter
            query = workspace.search
            plan = workspace.preferences.plan
            keep = workspace.preferences.keep
        }
    }

    static func prepare(items: [AIItem], request: Request) async -> Self {
        let now = Date.now
        func eligible(_ item: AIItem) -> Bool {
            item.blockedReason == nil && !request.keep.protects(item)
        }
        let candidates = items.filter { item in
            (request.project == nil || request.project == item.projectName)
                && request.plan.matches(item, now: now) && (!request.plan.eligibleOnly || eligible(item))
        }
        let groups = AIGroup.make(from: candidates, query: request.query, kind: request.category)
        let available = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.items.filter(eligible)) })
        return Self(groups: groups, visibleIDs: Set(groups.lazy.flatMap(\.items).map(\.id)),
                    eligible: available, eligibleBytes: available.values.flatMap { $0 }.totalBytes)
    }
}
