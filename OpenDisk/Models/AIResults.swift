import Foundation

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
        var project: String?
        var query: String
        var plan: AIPlan
        var keep: AIKeepRules
        var protectedDuplicateIDs: Set<String>
        var wakeRevision: Int

        @MainActor init(_ workspace: AIWorkspace, wakeRevision: Int = 0) {
            revision = workspace.revision
            scope = workspace.scope
            category = workspace.category
            project = workspace.projectFilter
            query = workspace.search
            plan = workspace.preferences.plan
            keep = workspace.preferences.keep
            protectedDuplicateIDs = workspace.protectedDuplicateIDs
            self.wakeRevision = wakeRevision
        }
    }

    static func prepare(items: [AIItem], request: Request, now: Date = .now) async -> Self {
        var nextRefresh: Date?
        func eligible(_ item: AIItem) -> Bool {
            item.blockedReason(at: now) == nil && !request.keep.protects(item)
                && !request.protectedDuplicateIDs.contains(item.id)
        }
        let candidates = items.filter { item in
            guard request.project == nil || request.project == item.projectName,
                  request.category == nil || request.category == item.kind,
                  let match = request.plan.matchingDate(for: item) else { return false }
            // Consider hidden rows as well. They can enter the profile or become selectable.
            if match > now {
                nextRefresh = min(match, nextRefresh ?? match)
                return false
            }
            if item.protection == nil, item.ageEligibleAt > now, !request.keep.protects(item) {
                nextRefresh = min(item.ageEligibleAt, nextRefresh ?? item.ageEligibleAt)
            }
            return !request.plan.eligibleOnly || eligible(item)
        }
        let groups = AIGroup.make(from: candidates, query: request.query, kind: request.category)
        let available = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.items.filter(eligible)) })
        return Self(groups: groups, visibleIDs: Set(groups.lazy.flatMap(\.items).map(\.id)),
                    eligible: available, eligibleBytes: available.values.flatMap { $0 }.totalBytes,
                    evaluatedAt: now, nextRefresh: nextRefresh)
    }
}
