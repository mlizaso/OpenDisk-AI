import Foundation
import Observation

@MainActor
@Observable
final class DiskAnalyzer {
    enum SortField { case name, size }
    private nonisolated static let pageSize = 100
    private static let minVisibleSize: Int64 = 1_024

    private(set) var sortField: SortField = .size
    private(set) var sortAscending = false
    private(set) var cacheCandidates: [CollectedFile] = []
    private(set) var revealedFilePath: String?
    private var orderedChildren: [FileTree.NodeID] = []
    private var orderingTask: Task<Void, Never>?
    var isOrdering: Bool { orderingTask != nil }
    private(set) var pageStart = 0

    var folderItemCount: Int { scanResult == nil ? rootItems.count : orderedChildren.count }
    var canShowMore: Bool { !isOrdering && pageStart + rootItems.count < folderItemCount }

    private(set) var rootItems: [FolderItem] = []
    private(set) var chartRoot: ChartItem?
    private(set) var isScanning = false
    private(set) var unreadableDirectories = 0
    private(set) var needsFullDiskAccess = false
    private(set) var totalDiskScannedBytes: Int64 = 0
    private(set) var itemsScanned = 0
    private(set) var scanPhase: ScanPhase = .scanning
    private(set) var scanStartDate: Date?
    private(set) var scanDuration: TimeInterval = 0
    private(set) var displayedTotalBytes: Int64 = 0
    private(set) var displayVersion = 0

    private(set) var searchResults: [FolderItem] = []
    private(set) var searchTotalMatches = 0
    private(set) var searchResultsVersion = 0
    private(set) var isSearchRunning = false
    private(set) var searchResultsArePartial = false

    var showsResults: Bool {
        isOrdering || !rootItems.isEmpty || (scanResult != nil && !searchQuery.isEmpty)
    }

    var currentFolderIsIncomplete: Bool {
        guard let node = nodeID(forPath: currentPath) else { return false }
        return scanResult?.tree.isUnreadable(node) == true
    }

    private let scanner: any DiskScanning
    private let hasFullDiskAccess: () -> Bool
    private var scanResult: ScanResult?
    private var resultIsPartial = false
    private var scanRootPath = ""
    private(set) var currentPath = ""
    private var scanTask: Task<ScanResult, Never>?
    private var generation = 0
    private var lastAppliedPartialSequence = 0
    private var searchIndex: SearchIndex?
    private var searchIndexIsPartial = false
    private var searchIndexBuildTask: Task<Void, Never>?
    private var searchQuery = ""
    private var searchScope: SearchScope = .all
    private var searchExclusions = Set<String>()
    private var searchSequence = 0
    private var searchTask: Task<Void, Never>?

    init(scanner: any DiskScanning = ScanEngine(),
         hasFullDiskAccess: @escaping () -> Bool = { FullDiskAccess.isGranted }) {
        self.scanner = scanner
        self.hasFullDiskAccess = hasFullDiskAccess
    }

    func scanDirectory(_ path: String) async {
        cancelCurrentScan()
        generation &+= 1
        let generation = self.generation

        needsFullDiskAccess = !ScanAccess.isSandboxed && path == "/" && !hasFullDiskAccess()
        isScanning = !needsFullDiskAccess
        totalDiskScannedBytes = 0
        itemsScanned = 0
        scanPhase = .scanning
        scanDuration = 0
        scanRootPath = path
        currentPath = path
        scanResult = nil
        resultIsPartial = false
        lastAppliedPartialSequence = 0
        rootItems = []
        orderingTask?.cancel()
        orderingTask = nil
        orderedChildren = []
        pageStart = 0
        revealedFilePath = nil
        cacheCandidates = []
        chartRoot = nil
        pendingChartNode = nil
        unreadableDirectories = 0
        displayedTotalBytes = 0
        displayVersion += 1
        searchIndexBuildTask?.cancel()
        searchIndexBuildTask = nil
        searchTask?.cancel()
        searchTask = nil
        searchIndex = nil
        searchIndexIsPartial = false
        searchSequence += 1
        searchResults = []
        searchResultsArePartial = false
        searchTotalMatches = 0
        isSearchRunning = isScanning && !searchQuery.isEmpty
        // A denial must also invalidate the last tree and any in-flight search.
        guard !needsFullDiskAccess else {
            scanStartDate = nil
            return
        }
        let startDate = Date()
        scanStartDate = startDate

        Task { [weak self] in
            let items = await Self.skeletonItems(forRoot: path)
            guard let self, self.generation == generation, self.isScanning,
                  self.scanResult == nil else { return }
            self.rootItems = items
            self.displayedTotalBytes = items.reduce(0) { $0 + $1.size }
            self.displayVersion += 1
        }

        let scanner = self.scanner
        let handleEvent: @Sendable (ScanEvent) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handle(event, generation: generation, startedAt: startDate)
            }
        }
        let task = Task {
            await scanner.scan(path: path, onEvent: handleEvent)
        }
        scanTask = task
        let result = await task.value
        guard scanTask == task else {
            if self.generation == generation {
                isScanning = false
                isSearchRunning = false
                scanStartDate = nil
            }
            return
        }
        scanTask = nil

        scanResult = result
        resultIsPartial = false
        refreshDisplayedItems()
        scanDuration = Date().timeIntervalSince(startDate)
        isScanning = false
        unreadableDirectories = result.unreadableDirectories
        totalDiskScannedBytes = result.tree.size(of: FileTree.rootID)
        itemsScanned = max(itemsScanned, result.tree.nodeCount - 1)
        rebuildSearchIndex()
        await orderingTask?.value
    }

    func cancelCurrentScan() {
        scanTask?.cancel()
        scanTask = nil
    }

    @discardableResult
    func navigateToPath(_ path: String) -> Bool {
        guard let node = nodeID(forPath: path), scanResult?.tree.isDirectory(node) == true else { return false }
        revealedFilePath = nil
        currentPath = path
        display(node: node)
        return true
    }

    @discardableResult
    func openSearchResult(_ item: FolderItem) -> Bool {
        if item.isDirectory { return navigateToPath(item.path) }
        guard let tree = scanResult?.tree, let node = nodeID(forPath: item.path),
              !tree.isDirectory(node) else { return false }
        let parent = tree.parent(of: node)
        currentPath = tree.path(of: parent)
        revealedFilePath = item.path
        display(node: parent)
        return true
    }

    private func cacheEntries(in tree: FileTree) -> [CollectedFile] {
        CleanableCacheCatalog.locations.compactMap { location in
            guard let node = nodeID(forPath: location.path), tree.isDirectory(node),
                  !tree.isUnreadable(node), tree.size(of: node) > 0 else { return nil }
            return CollectedFile(path: location.path, name: location.name,
                                 size: tree.size(of: node), isDirectory: true)
        }.sorted { $0.size > $1.size }
    }

    private func handle(_ event: ScanEvent, generation: Int, startedAt: Date) {
        guard generation == self.generation, isScanning else { return }

        switch event {
        case .progress(let progress):
            apply(progress, startedAt: startedAt)

        case .partial(let partial):
            guard partial.sequence > lastAppliedPartialSequence else { return }
            lastAppliedPartialSequence = partial.sequence
            scanResult = ScanResult(rootPath: scanRootPath, tree: partial.tree)
            resultIsPartial = true
            refreshDisplayedItems()
            if !searchQuery.isEmpty && searchIndex == nil && searchIndexBuildTask == nil {
                rebuildSearchIndex()
            }
        }
    }

    private func apply(_ progress: ScanProgress, startedAt: Date) {
        totalDiskScannedBytes = progress.scannedBytes
        itemsScanned = progress.itemsScanned
        scanPhase = progress.phase
    }

    private func refreshDisplayedItems() {
        if let node = nodeID(forPath: currentPath) {
            display(node: node)
        } else {
            revealedFilePath = nil
            currentPath = scanRootPath
            display(node: FileTree.rootID)
        }
    }

    private func display(node: FileTree.NodeID) {
        guard let tree = scanResult?.tree else { return }
        cacheCandidates = !resultIsPartial && node == FileTree.rootID ? cacheEntries(in: tree) : []
        displayedTotalBytes = tree.size(of: node)
        orderChildren(of: node, in: tree)
        scheduleChartRebuild(for: node)
    }

    func sort(by field: SortField) {
        guard let tree = scanResult?.tree, let node = nodeID(forPath: currentPath) else { return }
        sortAscending = field == sortField ? !sortAscending : field == .name
        sortField = field
        revealedFilePath = nil
        orderChildren(of: node, in: tree, limit: max(Self.pageSize, rootItems.count))
    }

    private func orderChildren(of node: FileTree.NodeID, in tree: FileTree, limit: Int? = nil) {
        // Order compact IDs once. Materialize paths and count children only on the requested page.
        orderingTask?.cancel()
        orderingTask = nil
        let children = tree.children(of: node)
        let field = sortField, ascending = sortAscending
        if children.count <= 4_096 {
            orderedChildren = Self.sorted(children, in: tree, by: field, ascending: ascending)
            showPage(in: tree, limit: limit)
            return
        }

        pageStart = 0
        rootItems = []
        orderedChildren = children
        orderingTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let ordered = await Task.detached(priority: .userInitiated) {
                Self.sorted(children, in: tree, by: field, ascending: ascending)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.orderingTask = nil
            self.orderedChildren = ordered
            self.showPage(in: tree, limit: limit)
        }
    }

    private nonisolated static func sorted(
        _ children: [FileTree.NodeID], in tree: FileTree, by field: SortField, ascending: Bool
    ) -> [FileTree.NodeID] {
        switch field {
        case .size:
            return children.sorted {
                let lhs = tree.size(of: $0), rhs = tree.size(of: $1)
                if lhs == rhs { return tree.name(of: $0) < tree.name(of: $1) }
                return ascending ? lhs < rhs : lhs > rhs
            }
        case .name:
            let direction: ComparisonResult = ascending ? .orderedAscending : .orderedDescending
            return children.sorted {
                let lhs = tree.name(of: $0), rhs = tree.name(of: $1)
                let order = lhs.localizedCaseInsensitiveCompare(rhs)
                return order == .orderedSame ? lhs < rhs : order == direction
            }
        }
    }

    private func showPage(in tree: FileTree, limit: Int?) {
        pageStart = 0
        var end = min(orderedChildren.count, limit ?? Self.pageSize)
        if let path = revealedFilePath, let target = nodeID(forPath: path),
           let rank = orderedChildren.firstIndex(of: target) {
            pageStart = rank / Self.pageSize * Self.pageSize
            end = min(orderedChildren.count, pageStart + Self.pageSize)
        } else if !resultIsPartial && sortField == .size && !sortAscending && limit == nil {
            // Keep the default overview compact. Small entries are still counted and expandable.
            let large = orderedChildren.prefix(end).prefix { tree.size(of: $0) > Self.minVisibleSize }
            if !large.isEmpty { end = large.count }
        }
        rootItems = folderItems(in: pageStart..<end)
        displayVersion += 1
    }

    func showMore() {
        let start = pageStart + rootItems.count
        guard canShowMore else { return }
        rootItems.append(contentsOf: folderItems(in: start..<min(start + Self.pageSize, folderItemCount)))
        displayVersion += 1
    }

    func showPrevious() {
        guard pageStart > 0 else { return }
        let start = max(0, pageStart - Self.pageSize)
        rootItems.insert(contentsOf: folderItems(in: start..<pageStart), at: 0)
        pageStart = start
        displayVersion += 1
    }

    func showAll() {
        guard scanResult != nil, !isOrdering else { return }
        let end = pageStart + rootItems.count
        rootItems.insert(contentsOf: folderItems(in: 0..<pageStart), at: 0)
        rootItems.append(contentsOf: folderItems(in: end..<folderItemCount))
        pageStart = 0
        displayVersion += 1
    }

    private var pendingChartNode: FileTree.NodeID?
    private var chartRebuildScheduled = false

    private func scheduleChartRebuild(for node: FileTree.NodeID) {
        if chartRoot?.path != currentPath { chartRoot = nil }
        pendingChartNode = node
        guard !chartRebuildScheduled else { return }
        chartRebuildScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.chartRebuildScheduled = false
                if let next = self.pendingChartNode { self.scheduleChartRebuild(for: next) }
            }
            guard let node = self.pendingChartNode, let tree = self.scanResult?.tree else { return }
            self.pendingChartNode = nil
            let generation = self.generation, path = self.currentPath
            let chart = await Task.detached(priority: .userInitiated) {
                ChartItem.build(from: tree, at: node, name: (path as NSString).lastPathComponent, path: path)
            }.value
            if self.generation == generation && self.pendingChartNode == nil {
                self.chartRoot = chart
            }
        }
    }

    func updateSearch(query: String, scope: SearchScope) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != searchQuery || scope != searchScope {
            searchResults = []
            searchTotalMatches = 0
            searchResultsArePartial = false
        }
        if !trimmed.isEmpty { revealedFilePath = nil }
        searchQuery = trimmed
        searchScope = scope
        runActiveSearch()
    }

    func updateSearchExclusions(_ paths: Set<String>) {
        guard searchExclusions != paths else { return }
        searchExclusions = paths
        guard !searchQuery.isEmpty else { return }
        runActiveSearch()
    }

    private func runActiveSearch() {
        searchSequence += 1
        let sequence = searchSequence
        searchTask?.cancel()
        searchTask = nil

        guard !needsFullDiskAccess, !searchQuery.isEmpty else {
            searchResults = []
            searchTotalMatches = 0
            searchResultsVersion += 1
            isSearchRunning = false
            return
        }
        guard let index = searchIndex else {
            isSearchRunning = true
            if searchIndexBuildTask == nil { rebuildSearchIndex() }
            return
        }

        isSearchRunning = true
        let query = searchQuery
        let scope = searchScope
        let exclusions = searchExclusions
        let fromPartial = searchIndexIsPartial
        searchTask = Task { [weak self] in
            let results = await index.search(query: query, scope: scope, excluding: exclusions)
            guard let self, !Task.isCancelled, self.searchSequence == sequence else { return }
            self.searchResults = results.items
            self.searchTotalMatches = results.totalMatches
            self.searchResultsVersion += 1
            self.searchResultsArePartial = fromPartial
            self.isSearchRunning = false
        }
    }

    private func rebuildSearchIndex() {
        searchIndexBuildTask?.cancel()
        guard let result = scanResult else {
            searchIndexBuildTask = nil
            return
        }
        let tree = result.tree
        let isPartial = resultIsPartial
        let generation = generation
        searchIndexBuildTask = Task { [weak self] in
            let index = await Task.detached(priority: .userInitiated) {
                SearchIndex(tree: tree)
            }.value
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.searchIndex = index
            self.searchIndexIsPartial = isPartial
            self.searchIndexBuildTask = nil
            self.runActiveSearch()
        }
    }

    private func nodeID(forPath path: String) -> FileTree.NodeID? {
        guard let result = scanResult else { return nil }
        return result.tree.nodeID(forPath: path, rootPath: result.rootPath)
    }

    private func folderItems(in range: Range<Int>) -> [FolderItem] {
        guard let tree = scanResult?.tree else { return [] }
        let prefix = currentPath.directoryPrefix
        return orderedChildren[range].map { child in
            let name = tree.name(of: child)
            return FolderItem(
                name: name, path: prefix + name, size: tree.size(of: child),
                isDirectory: tree.isDirectory(child), itemCount: tree.childCount(of: child)
            )
        }
    }

    private nonisolated static func skeletonItems(forRoot path: String) async -> [FolderItem] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readSkeleton(path))
            }
        }
    }

    private nonisolated static func readSkeleton(_ path: String) -> [FolderItem] {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .totalFileAllocatedSizeKey,
            .isSymbolicLinkKey, .isHiddenKey,
        ]
        guard let urls = FileManager.default.enumerator(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: Array(keys),
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else {
            return []
        }

        let prefix = path.directoryPrefix
        var directories: [FolderItem] = []
        var files: [FolderItem] = []
        for case let url as URL in urls {
            if directories.count + files.count == pageSize { break }
            let values = try? url.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true || values?.isHidden == true { continue }
            let isDirectory = values?.isDirectory ?? false
            let name = url.lastPathComponent
            let item = FolderItem(
                name: name,
                path: prefix + name,
                size: isDirectory ? 0 : Int64(values?.totalFileAllocatedSize ?? 0),
                isDirectory: isDirectory,
                itemCount: 0,
                sizeIsKnown: !isDirectory
            )
            if isDirectory {
                directories.append(item)
            } else {
                files.append(item)
            }
        }
        directories.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        files.sort { $0.size > $1.size }
        return directories + files
    }
}
