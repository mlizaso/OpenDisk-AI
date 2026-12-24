import Foundation
import Observation

@MainActor
@Observable
final class DiskAnalyzer {
    enum SortField { case name, size }
    private nonisolated static let pageSize = 100
    private nonisolated static let minVisibleSize: Int64 = 1_024

    private(set) var sortField: SortField = .size
    private(set) var sortAscending = false
    private(set) var cacheCandidates: [CollectedFile] = []
    private var revealedFile: FolderItem?
    var revealedFilePath: String? { revealedFile?.path }
    private var orderedChildren: [FileTree.NodeID] = []
    private var orderingTask: Task<Void, Never>?
    private var expandedLimit: Int?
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
        isOrdering || !rootItems.isEmpty || (scanResult != nil && search.isActive)
    }

    var canSearchCurrentFolder: Bool { currentPath != scanRootPath }
    var hasUnreadableSubfolders: Bool { scanResult?.tree.hasUnreadableSubfolders == true }

    var currentFolderIsIncomplete: Bool {
        guard let node = nodeID(forPath: currentPath) else { return false }
        return scanResult?.tree.isUnreadable(node) == true
    }

    private let scanner: any DiskScanning
    private let hasFullDiskAccess: () -> Bool
    private let preview: @Sendable (String) async -> [FolderItem]
    private var scanResult: ScanResult?
    private var resultIsPartial = false
    private var scanRootPath = ""
    private(set) var currentPath = ""
    private var scanTask: Task<ScanResult, Never>?
    private var generation = 0
    private var lastAppliedPartialSequence = 0
    private var searchIndex: SearchIndex?
    private var searchIndexIsPartial = false
    private var indexedPartialSequence = 0
    private var searchIndexBuildTask: Task<Void, Never>?
    private var search = DiskSearch()
    private var searchExclusions = Set<String>()
    private var searchSequence = 0
    private var searchTask: Task<Void, Never>?

    init(scanner: any DiskScanning = ScanEngine(),
         hasFullDiskAccess: @escaping () -> Bool = { FullDiskAccess.isGranted },
         preview: @escaping @Sendable (String) async -> [FolderItem] = DiskAnalyzer.skeletonItems) {
        self.scanner = scanner
        self.hasFullDiskAccess = hasFullDiskAccess
        self.preview = preview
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
        expandedLimit = nil
        revealedFile = nil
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
        indexedPartialSequence = 0
        searchSequence += 1
        searchResults = []
        searchResultsArePartial = false
        searchTotalMatches = 0
        isSearchRunning = isScanning && search.isActive
        // A denial must also invalidate the last tree and any in-flight search.
        guard !needsFullDiskAccess else {
            scanStartDate = nil
            return
        }
        let startDate = Date()
        scanStartDate = startDate

        Task { [weak self, preview] in
            let items = await preview(path)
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
        revealedFile = nil
        currentPath = path
        display(node: node)
        return true
    }

    @discardableResult
    func openSearchResult(_ item: FolderItem) -> Bool {
        guard let tree = scanResult?.tree,
              let node = Self.matchingNode(item, in: tree, root: scanRootPath) else { return false }
        if item.isDirectory { return navigateToPath(item.path) }
        let parent = tree.parent(of: node)
        currentPath = tree.path(of: parent)
        revealedFile = item
        display(node: parent)
        return true
    }

    private nonisolated static func matchingNode(
        _ item: FolderItem, in tree: FileTree, root: String
    ) -> FileTree.NodeID? {
        guard let node = tree.nodeID(forPath: item.path, rootPath: root) else { return nil }
        let current = FolderItem.Entry(identity: tree.identity(of: node),
                                       fileSize: tree.isDirectory(node) ? nil : tree.size(of: node))
        return current == item.entry ? node : nil
    }

    private func cacheEntries(in tree: FileTree) -> [CollectedFile] {
        CleanableCacheCatalog.locations.compactMap { location in
            guard let node = nodeID(forPath: location.path), tree.isDirectory(node),
                  !tree.isUnreadable(node), tree.size(of: node) > 0 else { return nil }
            return CollectedFile(path: location.path, name: location.name,
                                 size: tree.size(of: node), isDirectory: true, scanIdentity: tree.identity(of: node))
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
            if search.isActive { rebuildSearchIndex() }
        }
    }

    private func apply(_ progress: ScanProgress, startedAt: Date) {
        totalDiskScannedBytes = progress.scannedBytes
        itemsScanned = progress.itemsScanned
        scanPhase = progress.phase
    }

    private func refreshDisplayedItems() {
        if let node = nodeID(forPath: currentPath), scanResult?.tree.isDirectory(node) == true {
            display(node: node, refreshing: true)
        } else {
            revealedFile = nil
            currentPath = scanRootPath
            display(node: FileTree.rootID)
        }
    }

    private func display(node: FileTree.NodeID, refreshing: Bool = false) {
        guard let tree = scanResult?.tree else { return }
        cacheCandidates = !resultIsPartial && node == FileTree.rootID ? cacheEntries(in: tree) : []
        displayedTotalBytes = tree.size(of: node)
        scheduleChartRebuild(for: node)
        if !refreshing { expandedLimit = nil }
        // Let a pending sort publish its page before picking up newer partials.
        // Repeated snapshots must not keep restarting a slow first sort.
        if refreshing && resultIsPartial && isOrdering { return }
        loadChildren(tree.children(of: node), in: tree, keepRows: refreshing)
    }

    func sort(by field: SortField) {
        guard let tree = scanResult?.tree, let node = nodeID(forPath: currentPath) else { return }
        sortAscending = field == sortField ? !sortAscending : field == .name
        sortField = field
        revealedFile = nil
        expandedLimit = max(Self.pageSize, expandedLimit ?? rootItems.count)
        loadChildren(tree.children(of: node), in: tree)
    }

    private struct Page: Sendable {
        let ordered: [FileTree.NodeID]
        let start: Int
        let items: [FolderItem]
        let staleReveal: Bool
    }

    private func loadChildren(_ children: [FileTree.NodeID], in tree: FileTree,
                              keepRows: Bool = false, alreadySorted: Bool = false) {
        orderingTask?.cancel()
        orderingTask = nil
        let field = sortField, ascending = sortAscending
        let limit = expandedLimit, previousStart = pageStart
        let path = currentPath, reveal = revealedFile, root = scanRootPath
        let sequence = lastAppliedPartialSequence
        let compact = !resultIsPartial && field == .size && !ascending && limit == nil

        @Sendable func makePage() throws -> Page {
            let ordered: [FileTree.NodeID]
            if alreadySorted {
                ordered = children
            } else {
                ordered = try Self.sorted(children, in: tree, by: field, ascending: ascending)
            }
            let count = min(ordered.count, limit ?? Self.pageSize)
            var start = 0
            var end = count
            let target = reveal.flatMap { Self.matchingNode($0, in: tree, root: root) }
            if limit != .max, let target, let rank = ordered.firstIndex(of: target) {
                let targetStart = rank / Self.pageSize * Self.pageSize
                if limit == nil || rank < previousStart || rank >= previousStart + count {
                    start = targetStart
                } else {
                    start = previousStart
                }
                end = min(ordered.count, start + count)
            } else if compact {
                let large = ordered.prefix(end).prefix { tree.size(of: $0) > Self.minVisibleSize }
                if !large.isEmpty { end = large.count }
            }
            let items = try Self.folderItems(ordered[start..<end], in: tree, prefix: path.directoryPrefix)
            return Page(ordered: ordered, start: start, items: items, staleReveal: reveal != nil && target == nil)
        }

        if children.count <= 4_096 {
            if let page = try? makePage() { displayPage(page, sequence: sequence) }
        } else {
            if !keepRows {
                pageStart = 0
                rootItems = []
            }
            orderedChildren = children
            // Cancel the worker itself when navigation or a new sort supersedes it.
            orderingTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let page = try? makePage() else { return }
                await self?.displayPage(page, sequence: sequence)
            }
        }
    }

    private func displayPage(_ page: Page, sequence: Int) {
        guard !Task.isCancelled else { return }
        orderingTask = nil
        orderedChildren = page.ordered
        if page.staleReveal { revealedFile = nil }
        pageStart = page.start
        rootItems = page.items
        displayVersion += 1
        if resultIsPartial && sequence != lastAppliedPartialSequence,
           let tree = scanResult?.tree, let node = nodeID(forPath: currentPath) {
            loadChildren(tree.children(of: node), in: tree, keepRows: true)
        }
    }

    private nonisolated static func sorted(
        _ children: [FileTree.NodeID], in tree: FileTree, by field: SortField, ascending: Bool
    ) throws -> [FileTree.NodeID] {
        let direction: ComparisonResult = ascending ? .orderedAscending : .orderedDescending
        var comparisons = 0
        return try children.sorted {
            comparisons += 1
            if comparisons & 0xFFF == 0 { try Task.checkCancellation() }
            switch field {
            case .size:
                let lhs = tree.size(of: $0), rhs = tree.size(of: $1)
                if lhs == rhs { return tree.name(of: $0) < tree.name(of: $1) }
                return ascending ? lhs < rhs : lhs > rhs
            case .name:
                let lhs = tree.name(of: $0), rhs = tree.name(of: $1)
                let order = lhs.localizedCaseInsensitiveCompare(rhs)
                return order == .orderedSame ? lhs < rhs : order == direction
            }
        }
    }

    func showMore() {
        let start = pageStart + rootItems.count
        guard canShowMore else { return }
        rootItems.append(contentsOf: folderItems(in: start..<min(start + Self.pageSize, folderItemCount)))
        expandedLimit = rootItems.count
        displayVersion += 1
    }

    func showPrevious() {
        guard !isOrdering, pageStart > 0 else { return }
        let start = max(0, pageStart - Self.pageSize)
        rootItems.insert(contentsOf: folderItems(in: start..<pageStart), at: 0)
        pageStart = start
        expandedLimit = rootItems.count
        displayVersion += 1
    }

    func showAll() {
        guard let tree = scanResult?.tree, !isOrdering else { return }
        expandedLimit = .max
        loadChildren(orderedChildren, in: tree, keepRows: true, alreadySorted: true)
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
        updateSearch(DiskSearch(query: query, scope: scope))
    }

    func updateSearch(_ request: DiskSearch) {
        if request != search {
            searchResults = []
            searchTotalMatches = 0
            searchResultsArePartial = false
        }
        if request.isActive { revealedFile = nil }
        search = request
        runActiveSearch()
    }

    func updateSearchExclusions(_ paths: Set<String>) {
        guard searchExclusions != paths else { return }
        searchExclusions = paths
        guard search.isActive else { return }
        runActiveSearch()
    }

    private func runActiveSearch() {
        searchSequence += 1
        let sequence = searchSequence
        searchTask?.cancel()
        searchTask = nil

        guard !needsFullDiskAccess, search.isActive else {
            searchResults = []
            searchTotalMatches = 0
            searchResultsVersion += 1
            isSearchRunning = false
            return
        }
        if searchIndex == nil || (resultIsPartial && indexedPartialSequence != lastAppliedPartialSequence) {
            rebuildSearchIndex()
        }
        guard let index = searchIndex else {
            isSearchRunning = true
            return
        }

        isSearchRunning = true
        let request = search
        let folder = request.currentFolderOnly ? currentPath : nil
        let exclusions = searchExclusions
        let fromPartial = searchIndexIsPartial
        searchTask = Task { [weak self] in
            let results = await index.search(query: request.query, scope: request.scope, excluding: exclusions,
                                             within: folder, minimumSize: request.minimumSize, browse: request.browse)
            guard let self, !Task.isCancelled, self.searchSequence == sequence else { return }
            self.searchResults = results.items
            self.searchTotalMatches = results.totalMatches
            self.searchResultsVersion += 1
            self.searchResultsArePartial = fromPartial
            self.isSearchRunning = false
        }
    }

    private func rebuildSearchIndex() {
        // A large index can outlast several partial snapshots. Finish one build
        // at a time and pick up the newest tree when the search runs again.
        guard searchIndexBuildTask == nil, let result = scanResult else { return }
        let tree = result.tree
        let isPartial = resultIsPartial
        let sequence = lastAppliedPartialSequence
        let generation = generation
        searchIndexBuildTask = Task { [weak self] in
            let index = await Task.detached(priority: .userInitiated) {
                SearchIndex(tree: tree)
            }.value
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.searchIndexBuildTask = nil
            if isPartial && !self.resultIsPartial {
                self.rebuildSearchIndex()
                return
            }
            self.searchIndex = index
            self.searchIndexIsPartial = isPartial
            self.indexedPartialSequence = sequence
            self.runActiveSearch()
        }
    }

    private func nodeID(forPath path: String) -> FileTree.NodeID? {
        guard let result = scanResult else { return nil }
        return result.tree.nodeID(forPath: path, rootPath: result.rootPath)
    }

    private func folderItems(in range: Range<Int>) -> [FolderItem] {
        guard let tree = scanResult?.tree else { return [] }
        return (try? Self.folderItems(orderedChildren[range], in: tree, prefix: currentPath.directoryPrefix)) ?? []
    }

    private nonisolated static func folderItems(_ children: ArraySlice<FileTree.NodeID>,
                                               in tree: FileTree, prefix: String) throws -> [FolderItem] {
        try children.enumerated().map { index, child in
            if index & 0x3FF == 0 { try Task.checkCancellation() }
            let name = tree.name(of: child)
            return FolderItem(
                name: name, path: prefix + name, size: tree.size(of: child),
                isDirectory: tree.isDirectory(child), itemCount: tree.childCount(of: child),
                isIncomplete: tree.isUnreadable(child), scanIdentity: tree.identity(of: child)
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
