import Foundation

struct FolderItem: Identifiable, Hashable, Sendable {
    var id: String { path }

    let name: String
    let path: String
    let size: Int64
    let isDirectory: Bool
    let itemCount: Int
    var sizeIsKnown: Bool = true
    var isIncomplete: Bool = false
    var scanIdentity: FileTree.HardLinkKey?

    // A folder's size evolves as the scan fills it in. Files need a new
    // selection after their allocation changes, even if no ID was recorded.
    struct Entry: Equatable {
        let identity: FileTree.HardLinkKey?
        let fileSize: Int64?
    }

    var entry: Entry { Entry(identity: scanIdentity, fileSize: isDirectory ? nil : size) }

    var formattedSize: String {
        ByteFormatter.formatFileSize(size)
    }
}

struct DiskSelection {
    private var entries: [String: FolderItem.Entry] = [:]
    private var anchor: FolderItem?

    mutating func select(_ item: FolderItem) {
        entries = [item.path: item.entry]
        anchor = item
    }

    mutating func toggle(_ item: FolderItem) {
        entries[item.path] = contains(item) ? nil : item.entry
        anchor = item
    }

    mutating func extend(to item: FolderItem, in items: [FolderItem]) {
        guard anchor != nil, let start = items.firstIndex(where: isAnchor),
              let end = items.firstIndex(of: item) else {
            select(item)
            return
        }
        entries.removeAll(keepingCapacity: true)
        for row in items[min(start, end)...max(start, end)] where !row.path.hasPrefix("::") {
            entries[row.path] = row.entry
        }
    }

    mutating func remove(_ path: String) {
        entries[path] = nil
        if anchor?.path == path { anchor = nil }
    }

    mutating func exclude(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        entries = entries.filter { !paths.containsPathOrAncestor(of: $0.key) }
        if let anchor, paths.containsPathOrAncestor(of: anchor.path) { self.anchor = nil }
    }

    func files(in items: [FolderItem]) -> [CollectedFile] {
        guard !entries.isEmpty else { return [] }
        return items.compactMap { contains($0) ? CollectedFile($0) : nil }
    }

    func quickLookTarget(in items: [FolderItem]) -> FolderItem? {
        guard !entries.isEmpty || anchor != nil else { return nil }
        return items.first(where: contains) ?? items.first(where: isAnchor)
    }

    private func contains(_ item: FolderItem) -> Bool {
        entries[item.path] == item.entry
    }

    private func isAnchor(_ item: FolderItem) -> Bool {
        anchor?.path == item.path && anchor?.entry == item.entry
    }
}
