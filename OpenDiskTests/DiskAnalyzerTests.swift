import Foundation
import Testing
@testable import OpenDisk

private struct FakeScanner: DiskScanning {
    let result: ScanResult

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        onEvent(.progress(ScanProgress(
            scannedBytes: result.tree.size(of: FileTree.rootID),
            itemsScanned: result.tree.nodeCount
        )))
        return result
    }
}

private final class GatedScanner: DiskScanning, Sendable {
    private let finalResult: ScanResult
    private let snapshots = AsyncStream<PartialScanResult>.makeStream()

    init(partial: FileTree?, final: ScanResult) {
        finalResult = final
        if let partial { publish(partial, sequence: 1) }
    }

    func publish(_ tree: FileTree, sequence: Int) {
        snapshots.continuation.yield(PartialScanResult(sequence: sequence, tree: tree))
    }

    func release() { snapshots.continuation.finish() }

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        for await snapshot in snapshots.stream { onEvent(.partial(snapshot)) }
        return finalResult
    }
}

@Suite("DiskAnalyzer")
@MainActor
struct DiskAnalyzerTests {
    // A synthetic scanner must not list the user's real home or mounted
    // volumes while preparing its initial preview.
    private func makeAnalyzer(scanner: any DiskScanning) -> DiskAnalyzer {
        DiskAnalyzer(scanner: scanner, hasFullDiskAccess: { false }, preview: { _ in [] })
    }

    @Test("A saved folder bookmark must resolve to the selected scan root")
    func savedFolderGrant() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let bookmark = try folder.bookmarkData(options: .withSecurityScope)
        var stale = false
        let resolved = try #require(ScanAccess.resolveBookmark(bookmark, forRoot: folder.path, stale: &stale))
        #expect(resolved.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
        #expect(ScanAccess.resolveBookmark(bookmark, forRoot: folder.path + "-old", stale: &stale) == nil)
        #expect(ScanAccess.resolveBookmark(Data(), forRoot: folder.path, stale: &stale) == nil)
    }

    private static func makeResult(rootPath: String) -> ScanResult {
        var tree = FileTree(rootName: rootPath)
        let docs = tree.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "report.pdf", parent: docs, size: 50_000, isDirectory: false)
        tree.addNode(name: "movie.mov", parent: FileTree.rootID, size: 2_000_000, isDirectory: false)
        tree.addNode(name: "tiny.txt", parent: FileTree.rootID, size: 10, isDirectory: false)
        tree.rollUpDirectorySizes()
        return ScanResult(rootPath: rootPath, tree: tree)
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool, timeout: Duration = .seconds(5)
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("shows scan results sorted largest-first, hiding sub-1KB noise")
    func scanPopulatesSortedItems() async {
        let analyzer = makeAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")

        #expect(analyzer.isScanning == false)
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents"])
        #expect(analyzer.rootItems.first?.size == 2_000_000)
        #expect(analyzer.rootItems.last?.itemCount == 1)
        #expect(analyzer.folderItemCount == 3)
        #expect(analyzer.canShowMore)
        analyzer.showAll()
        #expect(analyzer.rootItems.last?.name == "tiny.txt")
        #expect(!analyzer.canShowMore)
        analyzer.sort(by: .size)
        #expect(analyzer.rootItems.first?.name == "tiny.txt")
        analyzer.sort(by: .size)
        #expect(!analyzer.canShowMore)
    }

    @Test("sorting uses all children before paging and extending the list")
    func sortAndPage() async {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        let folder = tree.addNode(name: "Folder", parent: FileTree.rootID, size: 0, isDirectory: true)
        for index in 0..<250 {
            tree.addNode(name: String(format: "part-%03d", index), parent: folder,
                         size: 2_000 + Int64(index), isDirectory: false)
        }
        tree.rollUpDirectorySizes()
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: ScanResult(rootPath: root, tree: tree)))
        await analyzer.scanDirectory(root)
        #expect(analyzer.navigateToPath(root + "/Folder"))
        #expect(analyzer.rootItems.first?.name == "part-249")
        #expect(analyzer.rootItems.count == 100)
        #expect(analyzer.folderItemCount == 250)
        analyzer.sort(by: .name)
        #expect(analyzer.rootItems.first?.name == "part-000")
        #expect(analyzer.rootItems.last?.name == "part-099")
        analyzer.showMore()
        #expect(analyzer.rootItems.count == 200)
        #expect(analyzer.rootItems.last?.name == "part-199")
        analyzer.sort(by: .name)
        #expect(analyzer.rootItems.first?.name == "part-249")
        analyzer.sort(by: .size)
        analyzer.sort(by: .size)
        #expect(analyzer.rootItems.first?.size == 2_000)
        analyzer.showAll()
        #expect(analyzer.rootItems.count == 250)
        #expect(Set(analyzer.rootItems.map(\.path)).count == 250)
        #expect(!analyzer.canShowMore)
        #expect(analyzer.navigateToPath(root))
        #expect(analyzer.folderItemCount == 1)
    }

    @Test("large root folders stay paged and stale sorts cannot replace a new folder")
    func largeRoot() async {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        let folder = tree.addNode(name: "Folder", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "only", parent: folder, size: 1, isDirectory: false)
        for index in 0..<5_000 {
            tree.addNode(name: "item-\(index)", parent: FileTree.rootID,
                         size: Int64(5_000 - index), isDirectory: false)
        }
        tree.rollUpDirectorySizes()
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: ScanResult(rootPath: root, tree: tree)))
        await analyzer.scanDirectory(root)
        #expect(analyzer.folderItemCount == 5_001)
        #expect(analyzer.rootItems.count == 100)
        analyzer.sort(by: .name)
        analyzer.sort(by: .size)
        analyzer.sort(by: .size)
        await waitUntil { !analyzer.isOrdering }
        #expect(analyzer.rootItems.first?.size == 1)
        #expect(analyzer.rootItems.count == 100)
        analyzer.showAll()
        #expect(analyzer.isOrdering && analyzer.rootItems.count == 100)
        await waitUntil { !analyzer.isOrdering }
        #expect(analyzer.rootItems.count == 5_001 && !analyzer.canShowMore)
        #expect(analyzer.rootItems.first?.size == 1 && analyzer.rootItems.last?.size == 5_000)
        analyzer.sort(by: .name)
        #expect(analyzer.navigateToPath(root + "/Folder"))
        await waitUntil { analyzer.chartRoot?.path == root + "/Folder" }
        #expect(analyzer.rootItems.map(\.name) == ["only"])
        #expect(analyzer.folderItemCount == 1)
        #expect(analyzer.chartRoot?.path == root + "/Folder")
    }

    @Test("expansion survives subsequent partial snapshots and the final tree")
    func preserveExpandedPages() async {
        let root = "/Volumes/Test"
        func tree(_ count: Int) -> FileTree {
            var tree = FileTree(rootName: root)
            for i in 0..<count {
                tree.addNode(name: "part-\(i)", parent: FileTree.rootID, size: Int64(i + 1), isDirectory: false)
            }
            tree.rollUpDirectorySizes()
            return tree
        }
        let scanner = GatedScanner(partial: tree(250), final: ScanResult(rootPath: root, tree: tree(360)))
        let analyzer = makeAnalyzer(scanner: scanner)
        async let scan: Void = analyzer.scanDirectory(root)
        await waitUntil { analyzer.folderItemCount == 250 }
        analyzer.showMore()
        scanner.publish(tree(310), sequence: 2)
        await waitUntil { analyzer.folderItemCount == 310 }
        #expect(analyzer.rootItems.count == 200)
        #expect(analyzer.rootItems.first?.name == "part-309")
        analyzer.showAll()
        scanner.release()
        await scan
        #expect(analyzer.rootItems.count == 360 && !analyzer.canShowMore)
        #expect(analyzer.rootItems.first?.name == "part-359")
        #expect(Set(analyzer.rootItems.map(\.path)).count == 360)
    }

    @Test("opening a tiny search hit jumps straight to its page and preserves the full folder")
    func revealBeyondPage() async throws {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        let folder = tree.addNode(name: "Needle", parent: FileTree.rootID, size: 0, isDirectory: true)
        for index in 0..<231 {
            tree.addNode(name: "other-\(index)", parent: folder, size: 4_096, isDirectory: false)
        }
        tree.addNode(name: "needle.txt", parent: folder, size: 0, isDirectory: false)
        tree.rollUpDirectorySizes()
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: ScanResult(rootPath: root, tree: tree)))
        await analyzer.scanDirectory(root)
        analyzer.updateSearch(query: "needle", scope: .folders)
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.map(\.name) == ["Needle"])
        analyzer.updateSearch(query: "needle", scope: .files)
        await waitUntil { !analyzer.isSearchRunning }
        let match = try #require(analyzer.searchResults.first)
        #expect(match.name == "needle.txt")
        #expect(analyzer.openSearchResult(match))
        analyzer.updateSearch(query: "", scope: .files)
        #expect(analyzer.currentPath == root + "/Needle")
        #expect(analyzer.revealedFilePath == match.path)
        #expect(analyzer.rootItems.contains(match))
        #expect(analyzer.folderItemCount == 232)
        #expect(analyzer.pageStart == 200)
        #expect(analyzer.rootItems.count <= 100)
        analyzer.showPrevious()
        #expect(analyzer.pageStart == 100)
        analyzer.showAll()
        #expect(analyzer.rootItems.count == 232)
        #expect(Set(analyzer.rootItems.map(\.path)).count == 232)
        #expect(analyzer.navigateToPath(root))
        #expect(analyzer.revealedFilePath == nil)
    }

    @Test("cache candidates are a separate review of existing scan entries")
    func reviewCandidates() async {
        let root = UserHome.path + "/.cache"
        var tree = FileTree(rootName: root)
        let models = tree.addNode(name: "huggingface", parent: FileTree.rootID, size: 0, isDirectory: true)
        let key = FileTree.HardLinkKey(device: UInt64(1), fileID: 42)
        let hub = tree.addScannedDirectory(name: "hub", under: models, key: key)
        tree.addNode(name: "model", parent: hub, size: 42_000, isDirectory: false)
        tree.rollUpDirectorySizes()
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: ScanResult(rootPath: root, tree: tree)))
        await analyzer.scanDirectory(root)
        #expect(analyzer.rootItems.map(\.name) == ["huggingface"])
        #expect(analyzer.folderItemCount == 1)
        #expect(analyzer.displayedTotalBytes == 42_000)
        #expect(analyzer.cacheCandidates.map(\.path) == [root + "/huggingface/hub"])
        #expect(analyzer.cacheCandidates.first?.scanIdentity == key)
        #expect(CleanableCacheCatalog.defaultSelection(in: analyzer.cacheCandidates).isEmpty)
        #expect(analyzer.navigateToPath(root + "/huggingface"))
        #expect(analyzer.cacheCandidates.isEmpty)
    }

    @Test("a replacement folder cannot enter the Collector from a stale list, path hit or ring")
    func staleCollectorEntry() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("reports")
        let file = folder.appendingPathComponent("draft")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data(count: 4096).write(to: file)
        var tree = await TraversalScanner.scan(
            path: root.path, rootName: root.path, metrics: ScanMetrics(), isCancelled: { false }
        )
        tree.rollUpDirectorySizes()
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: ScanResult(rootPath: root.path, tree: tree)))
        await analyzer.scanDirectory(root.path)
        let row = try #require(analyzer.rootItems.first)
        analyzer.updateSearch(query: folder.path, scope: .folders)
        await waitUntil { !analyzer.isSearchRunning && analyzer.chartRoot != nil }
        let hit = try #require(analyzer.searchResults.first)
        let chart = try #require(analyzer.chartRoot)
        let layout = RingsChartLayout.layout(root: chart, in: CGSize(width: 400, height: 400))
        let ring = try #require(layout.segments.first { $0.path == folder.path })
        let identity = try #require(VolumeAttributes.directoryIdentity(ofPath: folder.path))
        try fm.moveItem(at: folder, to: root.appendingPathComponent("old"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 4096).write(to: file)
        let collector = Collector()
        for entry in [CollectedFile(row), CollectedFile(hit), ring.collectedFile] {
            #expect(entry.scanIdentity == identity.key)
            #expect(!collector.add(entry))
        }
        #expect(collector.isEmpty && !collector.canUndo)
        #expect(collector.blockedNotice?.contains("Rescan") == true)
        #expect(try Data(contentsOf: file) == Data(repeating: 1, count: 4096))
    }

    @Test("A small replacement with the same allocation cannot be queued from the old scan or cache",
          arguments: [false, true])
    func staleSmallFile(cached: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("report")
        try Data(repeating: 1, count: 4096).write(to: file)
        var tree = await TraversalScanner.scan(
            path: root.path, rootName: root.path, metrics: ScanMetrics(), isCancelled: { false }
        )
        tree.rollUpDirectorySizes()
        if cached { tree = try #require(FileTree(serializedData: tree.serializedData())) }
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: ScanResult(rootPath: root.path, tree: tree)))
        await analyzer.scanDirectory(root.path)
        let row = try #require(analyzer.rootItems.first)
        let key = try #require(row.scanIdentity)
        analyzer.updateSearch(query: file.path, scope: .files)
        await waitUntil { !analyzer.isSearchRunning && analyzer.chartRoot != nil }
        let hit = try #require(analyzer.searchResults.first)
        let chart = try #require(analyzer.chartRoot)
        let layout = RingsChartLayout.layout(root: chart, in: CGSize(width: 400, height: 400))
        let ring = try #require(layout.segments.first { $0.path == file.path })
        let collector = Collector()
        #expect(collector.add(CollectedFile(row)))
        collector.undo()
        try fm.moveItem(at: file, to: root.appendingPathComponent("old"))
        try Data(repeating: 2, count: 4096).write(to: file)
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        #expect(info.st_blocks * 512 == row.size && info.st_ino != key.fileID)
        for entry in [CollectedFile(row), CollectedFile(hit), ring.collectedFile] {
            #expect(entry.scanIdentity == key)
            #expect(!collector.add(entry))
        }
        #expect(collector.isEmpty && collector.blockedNotice?.contains("Rescan") == true)
    }

    @Test("navigates into a directory and back from the completed tree")
    func navigationServesTreeSlices() async {
        let analyzer = makeAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")

        analyzer.navigateToPath("/Volumes/Test/Documents")
        #expect(analyzer.rootItems.map(\.name) == ["report.pdf"])
        #expect(analyzer.rootItems.first?.path == "/Volumes/Test/Documents/report.pdf")

        analyzer.navigateToPath("/Volumes/Test")
        #expect(analyzer.rootItems.count == 2)
    }

    @Test("A denied rescan discards prior search results, navigation, and progress")
    func deniedRescan() async {
        let path = "/Volumes/Test"
        let scanner = GatedScanner(partial: Self.makeResult(rootPath: path).tree,
                                   final: Self.makeResult(rootPath: path))
        let analyzer = makeAnalyzer(scanner: scanner)
        async let first: Void = analyzer.scanDirectory(path)
        await waitUntil { !analyzer.rootItems.isEmpty }
        analyzer.updateSearch(query: "report", scope: .all)
        await waitUntil { !analyzer.searchResults.isEmpty }
        #expect(analyzer.searchTotalMatches == 1)

        await analyzer.scanDirectory("/")
        scanner.release()
        await first
        #expect(analyzer.needsFullDiskAccess)
        #expect(!analyzer.isScanning && analyzer.scanStartDate == nil)
        #expect(analyzer.rootItems.isEmpty && analyzer.chartRoot == nil)
        #expect(analyzer.displayedTotalBytes == 0 && analyzer.searchTotalMatches == 0)
        #expect(analyzer.searchResults.isEmpty && !analyzer.searchResultsArePartial)
        #expect(!analyzer.navigateToPath(path + "/Documents"))
        analyzer.updateSearch(query: "movie", scope: .all)
        #expect(!analyzer.isSearchRunning)
        #expect(!analyzer.showsResults)
    }

    @Test("A read failure elsewhere does not hide global search or mark an empty folder unreadable")
    func searchFromEmptyFolder() async {
        let path = "/Volumes/Test"
        var tree = Self.makeResult(rootPath: path).tree
        tree.addNode(name: "Empty", parent: FileTree.rootID, size: 0, isDirectory: true)
        let locked = tree.addNode(name: "Locked", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.markUnreadable(locked)
        let result = ScanResult(rootPath: path, tree: tree, unreadableDirectories: 1)
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: result))
        await analyzer.scanDirectory(path)
        #expect(analyzer.showsResults && analyzer.unreadableDirectories == 1)
        #expect(analyzer.hasUnreadableSubfolders)
        analyzer.updateSearch(DiskSearch(scope: .incomplete, browse: true))
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.map(\.name) == ["Locked"])
        #expect(analyzer.searchResults.first?.isIncomplete == true)
        analyzer.updateSearch(DiskSearch())
        analyzer.showAll()
        #expect(analyzer.rootItems.filter(\.isIncomplete).map(\.name) == ["Locked"])
        #expect(analyzer.navigateToPath(path + "/Locked"))
        #expect(analyzer.currentFolderIsIncomplete)
        #expect(analyzer.navigateToPath(path + "/Empty"))
        #expect(!analyzer.currentFolderIsIncomplete && !analyzer.showsResults)
        analyzer.updateSearch(query: "report", scope: .all)
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.showsResults)
        #expect(analyzer.searchResults.map(\.name) == ["report.pdf"])
        analyzer.updateSearch(query: "", scope: .all)
        #expect(!analyzer.showsResults)
    }

    @Test("ignores navigation to paths outside the scanned tree")
    func navigationOutsideTreeIsIgnored() async {
        let analyzer = makeAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")
        let before = analyzer.rootItems

        analyzer.navigateToPath("/somewhere/else")
        #expect(analyzer.rootItems == before)
    }

    @Test("streams partial results while the scan is still running")
    func partialResultsAppearMidScan() async {
        var partial = FileTree(rootName: "/Volumes/Test")
        partial.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        partial.addNode(name: "movie.mov", parent: FileTree.rootID, size: 900_000, isDirectory: false)
        partial.rollUpDirectorySizes()

        let scanner = GatedScanner(
            partial: partial, final: Self.makeResult(rootPath: "/Volumes/Test")
        )
        let analyzer = makeAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { !analyzer.rootItems.isEmpty }

        #expect(analyzer.isScanning)
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents"])
        #expect(analyzer.rootItems.first?.size == 900_000)

        scanner.release()
        await scanCompleted

        #expect(analyzer.isScanning == false)
        #expect(analyzer.rootItems.first?.size == 2_000_000)
        #expect(analyzer.scanDuration > 0)
    }

    @Test("shows a skeleton of top-level names before any scan data arrives")
    func skeletonAppearsBeforeScanData() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskAnalyzerSkeleton-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Stuff", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data(count: 4_096).write(to: root.appendingPathComponent("file.bin"))
        defer { try? FileManager.default.removeItem(at: root) }

        let scanner = GatedScanner(
            partial: nil,
            final: ScanResult(rootPath: root.path, tree: FileTree(rootName: root.path))
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory(root.path)
        await waitUntil { !analyzer.rootItems.isEmpty }

        #expect(analyzer.isScanning)
        #expect(analyzer.rootItems.map(\.name) == ["Stuff", "file.bin"])
        #expect(analyzer.rootItems.first?.sizeIsKnown == false)
        #expect(analyzer.rootItems.last?.sizeIsKnown == true)

        scanner.release()
        await scanCompleted
        #expect(analyzer.isScanning == false)
    }

    @Test("search finds entries anywhere in the finished tree")
    func searchFindsNestedEntries() async {
        let analyzer = makeAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")

        analyzer.updateSearch(query: "REPORT", scope: .all)
        await waitUntil { !analyzer.searchResults.isEmpty }

        #expect(analyzer.searchResults.map(\.name) == ["report.pdf"])
        #expect(analyzer.searchResults.first?.path == "/Volumes/Test/Documents/report.pdf")
        #expect(analyzer.searchResultsArePartial == false)
        #expect(analyzer.isSearchRunning == false)

        analyzer.updateSearch(query: "tiny", scope: .all)
        await waitUntil { analyzer.searchResults.first?.name == "tiny.txt" }
        #expect(analyzer.searchTotalMatches == 1)

        analyzer.updateSearch(query: "", scope: .all)
        #expect(analyzer.searchResults.isEmpty)
        #expect(analyzer.searchTotalMatches == 0)
    }

    @Test("mid-scan search answers from the partial tree, then refines")
    func searchDuringScanUsesPartialThenFinal() async {
        var partial = FileTree(rootName: "/Volumes/Test")
        partial.addNode(name: "movie.mov", parent: FileTree.rootID, size: 900_000, isDirectory: false)
        partial.rollUpDirectorySizes()

        let scanner = GatedScanner(
            partial: partial, final: Self.makeResult(rootPath: "/Volumes/Test")
        )
        let analyzer = makeAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { !analyzer.rootItems.isEmpty }

        analyzer.updateSearch(query: "movie", scope: .all)
        await waitUntil { !analyzer.searchResults.isEmpty }
        #expect(analyzer.searchResultsArePartial)
        #expect(analyzer.searchResults.first?.size == 900_000)

        analyzer.updateSearch(query: "report", scope: .files)
        await waitUntil { analyzer.isSearchRunning == false }
        #expect(analyzer.searchResults.isEmpty)

        scanner.release()
        await scanCompleted

        await waitUntil { !analyzer.searchResults.isEmpty }
        #expect(analyzer.searchResults.map(\.name) == ["report.pdf"])
        #expect(analyzer.searchResultsArePartial == false)
    }

    @Test("largest files stays scoped across partial scans, filters, collection and reveal")
    func browseLargestFiles() async throws {
        let root = "/Volumes/Test"
        let documents = root + "/Documents"
        var partial = FileTree(rootName: root)
        let folder = partial.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        partial.addNode(name: "draft", parent: folder, size: 8_000, isDirectory: false)
        partial.addNode(name: "outside", parent: FileTree.rootID, size: 90_000, isDirectory: false)
        partial.rollUpDirectorySizes()
        let scanner = GatedScanner(partial: partial, final: Self.makeResult(rootPath: root))
        let analyzer = makeAnalyzer(scanner: scanner)
        async let scan: Void = analyzer.scanDirectory(root)
        await waitUntil { !analyzer.rootItems.isEmpty }
        #expect(!analyzer.canSearchCurrentFolder)
        #expect(analyzer.navigateToPath(documents))
        #expect(analyzer.canSearchCurrentFolder)
        var search = DiskSearch(scope: .files, currentFolderOnly: true, browse: true)
        analyzer.updateSearch(search)
        await waitUntil { analyzer.searchResultsArePartial }
        #expect(analyzer.searchResults.map(\.name) == ["draft"])

        scanner.release()
        await scan
        await waitUntil { !analyzer.searchResultsArePartial && !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.map(\.name) == ["report.pdf"])
        analyzer.updateSearchExclusions([documents])
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.isEmpty && analyzer.showsResults)
        analyzer.updateSearchExclusions([])
        search.currentFolderOnly = false
        search.minimumSize = 50_001
        analyzer.updateSearch(search)
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.map(\.name) == ["movie.mov"])
        let result = try #require(analyzer.searchResults.first)
        #expect(analyzer.openSearchResult(result))
        analyzer.updateSearch(DiskSearch())
        #expect(analyzer.currentPath == root && !analyzer.canSearchCurrentFolder)
        #expect(analyzer.revealedFilePath == result.path)
        #expect(!analyzer.isSearchRunning && analyzer.searchResults.isEmpty)
    }

    @Test("active and reopened searches pick up newer partial snapshots before scan completion")
    func successivePartialSearches() async {
        let root = "/Volumes/Test"
        func tree(_ name: String) -> FileTree {
            var tree = FileTree(rootName: root)
            tree.addNode(name: name, parent: FileTree.rootID, size: 2_048, isDirectory: false)
            tree.rollUpDirectorySizes()
            return tree
        }
        let scanner = GatedScanner(partial: tree("other"), final: ScanResult(rootPath: root, tree: tree("final")))
        let analyzer = makeAnalyzer(scanner: scanner)
        async let scan: Void = analyzer.scanDirectory(root)
        await waitUntil { analyzer.rootItems.first?.name == "other" }
        analyzer.updateSearch(query: "hit", scope: .files)
        await waitUntil { analyzer.searchResultsArePartial && !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.isEmpty && analyzer.searchResultsArePartial)
        scanner.publish(tree("first-hit"), sequence: 2)
        await waitUntil { analyzer.searchResults.first?.name == "first-hit" }
        #expect(analyzer.isScanning && analyzer.searchResults.map(\.name) == ["first-hit"])
        analyzer.updateSearch(query: "", scope: .files)
        scanner.publish(tree("second-hit"), sequence: 3)
        await waitUntil { analyzer.rootItems.first?.name == "second-hit" }
        analyzer.updateSearch(query: "hit", scope: .files)
        await waitUntil { analyzer.searchResults.first?.name == "second-hit" }
        #expect(analyzer.isScanning && analyzer.searchResults.map(\.name) == ["second-hit"])
        scanner.release()
        await scan
        await waitUntil { !analyzer.searchResultsArePartial && !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.isEmpty && analyzer.searchTotalMatches == 0)
    }

    @Test("a browsed folder replaced by a file returns to the scan root")
    func folderBecomesFile() async {
        let root = "/Volumes/Test"
        let path = root + "/Documents"
        var final = FileTree(rootName: root)
        final.addNode(name: "Documents", parent: FileTree.rootID, size: 8192, isDirectory: false)
        final.rollUpDirectorySizes()
        let scanner = GatedScanner(partial: Self.makeResult(rootPath: root).tree,
                                   final: ScanResult(rootPath: root, tree: final))
        let analyzer = makeAnalyzer(scanner: scanner)
        async let scan: Void = analyzer.scanDirectory(root)
        await waitUntil { !analyzer.rootItems.isEmpty }
        #expect(analyzer.navigateToPath(path))
        scanner.release()
        await scan
        #expect(analyzer.currentPath == root)
        #expect(analyzer.rootItems.map(\.path) == [path])
        #expect(analyzer.rootItems.first?.isDirectory == false)
    }

    @Test("selection follows a growing folder but never rebinds a drag or Quick Look to a replacement")
    func selectionAcrossSnapshots() {
        func folder(_ id: UInt64, size: Int64) -> FolderItem {
            FolderItem(name: "reports", path: "/root/reports", size: size, isDirectory: true, itemCount: 1,
                       scanIdentity: FileTree.HardLinkKey(device: UInt64(1), fileID: id))
        }
        let first = folder(10, size: 4096)
        let growing = folder(10, size: 8192)
        let replacement = folder(20, size: 8192)
        let retyped = FolderItem(name: first.name, path: first.path, size: first.size,
                                 isDirectory: false, itemCount: 0, scanIdentity: first.scanIdentity)
        let file = FolderItem(name: "file", path: "/root/file", size: 4096, isDirectory: false, itemCount: 0)
        let changed = FolderItem(name: file.name, path: file.path, size: 8192, isDirectory: false, itemCount: 0)
        var selection = DiskSelection()
        selection.select(first)
        selection.toggle(file)
        #expect(selection.files(in: [growing, file]) == [CollectedFile(growing), CollectedFile(file)])
        #expect(selection.files(in: [retyped, file]) == [CollectedFile(file)])
        #expect(selection.files(in: [replacement, file]) == [CollectedFile(file)])
        #expect(selection.quickLookTarget(in: [replacement, file]) == file)
        #expect(selection.files(in: [replacement, changed]).isEmpty)
        #expect(selection.quickLookTarget(in: [replacement, changed]) == nil)
        selection.toggle(changed)
        #expect(selection.files(in: [replacement, changed]) == [CollectedFile(changed)])
        selection.exclude(["/root"])
        #expect(selection.files(in: [first, changed]).isEmpty)
        #expect(selection.quickLookTarget(in: [first, changed]) == nil)
    }

    @Test("Shift selection discards a replaced anchor and excludes synthetic rows")
    func selectionAnchor() {
        func row(_ name: String, size: Int64 = 4096) -> FolderItem {
            FolderItem(name: name, path: name, size: size, isDirectory: false, itemCount: 0)
        }
        let start = row("/start"), middle = row("/middle"), end = row("/end")
        var selection = DiskSelection()
        selection.select(start)
        let items = [start, row("::synthetic"), middle, end]
        selection.extend(to: end, in: items)
        #expect(selection.files(in: items).map(\.path) == [start.path, middle.path, end.path])
        let replaced = [row("/start", size: 8192), middle, end]
        selection.extend(to: end, in: replaced)
        #expect(selection.files(in: replaced).map(\.path) == [end.path])
        selection.remove(end.path)
        #expect(selection.quickLookTarget(in: replaced) == nil)
    }

    @Test("a replacement or changed allocation invalidates an earlier search hit and reveal",
          arguments: [false, true], [false, true])
    func staleSearchReveal(tracked: Bool, replaced: Bool) async throws {
        let root = "/Volumes/Test"
        func tree(_ key: UInt64, linked: Bool = true, size: Int64 = 8192) -> FileTree {
            var tree = FileTree(rootName: root)
            tree.addScannedFile(DirectoryFileEntry(name: "report", size: size, fileID: key, linkCount: linked ? 2 : 1),
                                under: FileTree.rootID, device: 1)
            tree.rollUpDirectorySizes()
            return tree
        }
        let final = replaced ? tree(20) : tree(10, linked: tracked, size: 16_384)
        let scanner = GatedScanner(partial: tree(10, linked: tracked), final: ScanResult(rootPath: root, tree: final))
        let analyzer = makeAnalyzer(scanner: scanner)
        async let scan: Void = analyzer.scanDirectory(root)
        analyzer.updateSearch(query: root + "/report", scope: .files)
        await waitUntil { !analyzer.searchResults.isEmpty }
        guard let hit = analyzer.searchResults.first else {
            scanner.release()
            await scan
            Issue.record("The initial search did not return the tracked file")
            return
        }
        #expect(analyzer.openSearchResult(hit))
        analyzer.updateSearch(DiskSearch())
        #expect(analyzer.revealedFilePath == hit.path)
        scanner.release()
        await scan
        #expect(analyzer.revealedFilePath == nil)
        #expect(!analyzer.openSearchResult(hit))
        let replacement = try #require(analyzer.rootItems.first)
        #expect(replacement.path == hit.path && replacement.entry != hit.entry)
        #expect(analyzer.openSearchResult(replacement))
    }

    @Test("An active search updates for collection, rescans and undo without retyping")
    func searchExclusions() async {
        let root = "/Volumes/Test"
        let analyzer = makeAnalyzer(scanner: FakeScanner(result: Self.makeResult(rootPath: root)))
        await analyzer.scanDirectory(root)
        analyzer.updateSearch(query: "report", scope: .files)
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchTotalMatches == 1)
        analyzer.updateSearchExclusions([root + "/Documents/report.pdf"])
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.isEmpty && analyzer.searchTotalMatches == 0)
        await analyzer.scanDirectory(root)
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.isEmpty && analyzer.searchTotalMatches == 0)
        analyzer.updateSearchExclusions([])
        await waitUntil { !analyzer.isSearchRunning }
        #expect(analyzer.searchResults.map(\.name) == ["report.pdf"])
        #expect(analyzer.searchTotalMatches == 1)
    }
}
