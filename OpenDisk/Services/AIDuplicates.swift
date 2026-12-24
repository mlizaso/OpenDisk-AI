import CryptoKit
import Darwin
import Foundation

enum AIDuplicates {
    struct Group: Identifiable, Hashable, Sendable {
        let items: [AIItem]
        var id: String { items[0].id }
        var newest: AIItem {
            items.max { $0.modified == $1.modified ? $0.id > $1.id : $0.modified < $1.modified } ?? items[0]
        }
    }

    enum Progress: Sendable, Equatable {
        case inspecting(Int, total: Int)
        case comparing(Int, total: Int)
        case rechecking
    }

    // Only content-verified groups reach this policy. It lives for the current
    // inventory so leaving the duplicate view cannot unlock the last copy.
    struct Safeguards {
        private var groups = Set<Group>()

        mutating func register(_ result: Result) {
            groups.formUnion(result.groups)
        }

        func contains(_ group: Group) -> Bool { groups.contains(group) }

        func preserveOne(in proposed: inout [String: AIItem], previous: [String: AIItem]) {
            for group in groups where group.items.allSatisfy({ proposed[$0.id] != nil }) {
                // Prefer a previously unchecked file when a bulk selection
                // includes every copy. Verification can also follow selection.
                let keep = group.items.first { previous[$0.id] == nil } ?? group.items[0]
                proposed[keep.id] = nil
            }
        }

        func limits(in selection: [String: AIItem]) -> SelectionLimits {
            var result = SelectionLimits()
            for group in groups {
                let remaining = group.items.compactMap { selection[$0.id] == nil ? $0.id : nil }
                if remaining.count == 1 {
                    result.protectedIDs.insert(remaining[0])
                } else if !remaining.isEmpty {
                    result.choices.append(remaining)
                }
            }
            return result
        }

        func checks(removing reviewed: [AIItem]) -> [String: [SurvivorCheck]] {
            let removing = Set(reviewed.map(\.id))
            var checks: [String: [SurvivorCheck]] = [:]
            for group in groups {
                let check = SurvivorCheck(copies: group.items.filter { !removing.contains($0.id) })
                for item in group.items where removing.contains(item.id) {
                    checks[item.id, default: []].append(check)
                }
            }
            return checks
        }
    }

    // Any one unchecked copy may be selected by itself. Bulk actions need
    // to reserve a survivor only if they would select every remaining copy.
    struct SelectionLimits: Equatable, Sendable {
        fileprivate(set) var protectedIDs = Set<String>()
        fileprivate var choices = [[String]]()

        func reservations(for available: [AIGroup.ID: [AIItem]]) -> (group: Set<String>, total: Set<String>) {
            guard !choices.isEmpty else { return ([], []) }
            var sources = [String: AIGroup.ID]()
            for (source, items) in available {
                for item in items { sources[item.id] = source }
            }
            var group = Set<String>(), total = Set<String>()
            for remaining in choices {
                guard let first = remaining.first, let source = sources[first] else { continue }
                // Use the same order and first unchecked survivor as preserveOne.
                if remaining.allSatisfy({ sources[$0] == source && !group.contains($0) }) {
                    group.insert(first)
                }
                if remaining.allSatisfy({ sources[$0] != nil && !total.contains($0) }) {
                    total.insert(first)
                }
            }
            return (group, total)
        }
    }

    struct SurvivorCheck: Sendable {
        let copies: [AIItem]

        func validate() throws {
            guard copies.contains(where: { AIDuplicates.currentFile($0) != nil }) else {
                throw CocoaError(.fileReadUnknown, userInfo: [
                    NSLocalizedDescriptionKey: "No unchanged duplicate would remain. Rescan and verify the files again."
                ])
            }
        }
    }

    private struct Hint: Hashable {
        let name: String
        let bytes: Int64
        let kind: AIKind
    }

    static func candidates(_ items: [AIItem]) -> [Group] {
        let hints = Dictionary(grouping: items.filter { $0.bytes > 0 }) {
            Hint(name: ($0.path as NSString).lastPathComponent, bytes: $0.bytes, kind: $0.kind)
        }
        return groups(hints.values)
    }

    private static func groups(_ values: some Sequence<[AIItem]>) -> [Group] {
        values.filter { $0.count > 1 }.map { Group(items: $0.sorted { $0.id < $1.id }) }
            .sorted { lhs, rhs in
                let a = lhs.items[0].bytes, b = rhs.items[0].bytes
                return a == b ? lhs.id < rhs.id : a > b
            }
    }

    struct Result: Sendable {
        let groups: [Group]
        let checked: Int
        let skipped: Int

        // An earlier file can change while a later file is still being hashed.
        // Reopen each path by name, including paths whose original fd stayed valid.
        func revalidated() throws -> Self {
            var changed = 0
            var current: [Group] = []
            for group in groups {
                let items = try group.items.filter { item in
                    try Task.checkCancellation()
                    return AIDuplicates.currentFile(item) != nil
                }
                changed += group.items.count - items.count
                if items.count > 1 { current.append(Group(items: items)) }
            }
            return Self(groups: current, checked: checked - changed, skipped: skipped + changed)
        }
    }

    private static func currentFile(_ item: AIItem) -> MacAIService.Entry? {
        guard item.target == .mac, item.blockedReason == nil, !item.path.utf8.contains(0),
              let entry = try? MacAIService.Entry.read(item.path),
              entry.isFile, entry.isOwned, entry.info.st_size > 0,
              let current = try? entry.item(rule: AIRule(item.tool, item.kind, entry.name),
                                            revalidating: true, excluding: [], onIncomplete: {}),
              current.fingerprint == item.fingerprint, current.blockedReason == nil else { return nil }
        return entry
    }

    // Only called by the explicit file comparison button. Never inspect folders,
    // protected stores or container contents. Hash only repeated logical sizes.
    static func verify(_ items: [AIItem], keep: AIKeepRules, includeSessions: Bool = true,
                       progress: (@MainActor @Sendable (Progress) -> Void)? = nil) async throws -> Result {
        let protections = AIKeepRules.Index(keep)
        var sizes: [off_t: [(AIItem, stat)]] = [:]
        var seen: Set<MacAIService.Entry.Identity> = []
        var checked = 0, skipped = 0
        let local = items.filter { $0.target == .mac }
        for (index, item) in local.enumerated() {
            try Task.checkCancellation()
            if index.isMultiple(of: 128) { await progress?(.inspecting(index, total: local.count)) }
            guard (includeSessions || item.kind != .sessions),
                  !protections.protects(item), let entry = currentFile(item),
                  seen.insert(entry.identity).inserted else {
                skipped += 1
                continue
            }
            sizes[entry.info.st_size, default: []].append((item, entry.info))
        }
        var matches: [Data: [AIItem]] = [:]
        let total = sizes.values.reduce(0) { $0 + ($1.count > 1 ? $1.count : 0) }
        var processed = 0
        for entries in sizes.values where entries.count > 1 {
            for (item, info) in entries {
                try Task.checkCancellation()
                if processed.isMultiple(of: 32) || info.st_size >= 16 * 1024 * 1024 {
                    await progress?(.comparing(processed, total: total))
                }
                if let digest = try digest(item.path, info) {
                    matches[digest, default: []].append(item)
                    checked += 1
                } else { skipped += 1 }
                processed += 1
            }
        }
        try Task.checkCancellation()
        await progress?(.rechecking)
        return try Result(groups: groups(matches.values), checked: checked, skipped: skipped).revalidated()
    }

    private static func digest(_ path: String, _ original: stat) throws -> Data? {
        let fd = open(MacAIService.physicalPath(path), O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        func unchanged() -> Bool {
            var current = stat()
            return fstat(fd, &current) == 0 && current.st_dev == original.st_dev
                && current.st_ino == original.st_ino && current.st_size == original.st_size
                && current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec
                && current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
        }
        guard unchanged() else { return nil }
        var hash = SHA256(), remaining = original.st_size
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while remaining > 0 {
            try Task.checkCancellation()
            let count = read(fd, &buffer, min(buffer.count, Int(remaining)))
            guard count > 0 else { return nil }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            remaining -= Int64(count)
        }
        guard unchanged() else { return nil }
        return Data(hash.finalize())
    }
}
