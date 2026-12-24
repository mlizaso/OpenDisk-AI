import CryptoKit
import Darwin
import Foundation

enum AIDuplicates {
    struct Group: Identifiable, Hashable, Sendable {
        let items: [AIItem]
        var id: String { items[0].id }
    }

    // Only content-verified groups reach this policy. It lives for the current
    // inventory so leaving the duplicate view cannot unlock the last copy.
    struct Safeguards {
        private var groups = Set<Group>()

        mutating func register(_ result: Result) {
            groups.formUnion(result.groups)
        }

        func preserveOne(in proposed: inout [String: AIItem], previous: [String: AIItem]) {
            for group in groups where group.items.allSatisfy({ proposed[$0.id] != nil }) {
                // Prefer a previously unchecked file when a bulk selection
                // includes every copy. Verification can also follow selection.
                let keep = group.items.first { previous[$0.id] == nil } ?? group.items[0]
                proposed[keep.id] = nil
            }
        }

        func protectedIDs(in selection: [String: AIItem]) -> Set<String> {
            guard !selection.isEmpty else { return [] }
            var protected = Set<String>()
            for group in groups {
                let remaining = group.items.lazy.filter { selection[$0.id] == nil }.prefix(2)
                if remaining.count == 1, let copy = remaining.first { protected.insert(copy.id) }
            }
            return protected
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
            .sorted { $0.items[0].bytes > $1.items[0].bytes }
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
    static func verify(_ items: [AIItem], keep: AIKeepRules) async throws -> Result {
        var sizes: [off_t: [(AIItem, stat)]] = [:]
        var seen: Set<MacAIService.Entry.Identity> = []
        var checked = 0, skipped = 0
        for item in items where item.target == .mac {
            try Task.checkCancellation()
            guard !keep.protects(item), let entry = currentFile(item),
                  seen.insert(entry.identity).inserted else {
                skipped += 1
                continue
            }
            sizes[entry.info.st_size, default: []].append((item, entry.info))
        }
        var matches: [Data: [AIItem]] = [:]
        for entries in sizes.values where entries.count > 1 {
            for (item, info) in entries {
                try Task.checkCancellation()
                if let digest = try digest(item.path, info) {
                    matches[digest, default: []].append(item)
                    checked += 1
                } else { skipped += 1 }
            }
        }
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
