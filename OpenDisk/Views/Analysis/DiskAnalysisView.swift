import AppKit
import QuickLook
import QuickLookUI
import SwiftUI

struct DiskAnalysisView: View {
    let rootPath: String
    let rootName: String

    @Environment(\.dismiss) private var dismiss
    @Environment(ScanAccess.self) private var scanAccess
    @State private var analyzer = DiskAnalyzer()
    @State private var collector = Collector()
    @State private var isCollectorTargeted = false
    @State private var currentPath: String
    @State private var breadcrumbs: [String] = []
    @State private var hasAccess: Bool?
    @State private var search = DiskSearch()
    @State private var searchPresented = false
    @State private var isShowingUnmountConfirmation = false
    @State private var selectedPaths = Set<String>()
    @State private var selectionAnchor: String?
    @State private var quickLookURL: URL?
    @State private var quickLookKeyMonitor: Any?
    @State private var review: CollectorReview?
    private let totalUsedDiskSpace: Int64
    @State private var volumeCapacity: VolumeCapacity?

    init(
        rootPath: String,
        rootName: String = "Computer",
        totalUsedSpace: Int64 = 0
    ) {
        self.rootPath = rootPath
        self.rootName = rootName
        self.totalUsedDiskSpace = totalUsedSpace
        self._currentPath = State(initialValue: rootPath)
    }

    var body: some View {
        VStack(spacing: 0) {
            if hasAccess == true {
                analysis
            } else if hasAccess == false {
                ContentUnavailableView(
                    "Folder Access Required", systemImage: "lock.slash",
                    description: Text("Go back and choose the folder again. It may have moved or its access may have expired.")
                )
            } else {
                ProgressView()
            }
        }
        .onAppear { hasAccess = scanAccess.beginAccess(toPath: rootPath) }
        .onDisappear {
            if hasAccess == true { scanAccess.endAccess(toPath: rootPath) }
            hasAccess = nil
        }
    }

    private var analysis: some View {
        VStack(spacing: 0) {
            BreadcrumbBar(
                currentPath: currentPath,
                rootPath: rootPath,
                rootName: rootName,
                onNavigate: navigateToPath
            )

            if analyzer.unreadableDirectories > 0 {
                HStack {
                    Label("Some folders couldn’t be fully read. Disk usage may be incomplete.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    if analyzer.hasUnreadableSubfolders {
                        Button("Show Folders") {
                            search = DiskSearch(scope: .incomplete, browse: true)
                            clearSelection()
                        }
                        .controlSize(.small)
                    }
                }
                .font(.callout)
                .padding(.vertical, 6)
            }

            if analyzer.showsResults {
                GeometryReader { geometry in
                    HSplitView {
                        listPane
                            .frame(
                                minWidth: 320,
                                idealWidth: geometry.size.width * 0.6,
                                maxWidth: .infinity, maxHeight: .infinity
                            )

                        collectorDropArea(chartPane)
                            .frame(
                                minWidth: 280,
                                idealWidth: geometry.size.width * 0.4,
                                maxWidth: .infinity, maxHeight: .infinity
                            )
                    }
                }
                ScanStatusBar(
                    isScanning: analyzer.isScanning,
                    phase: analyzer.scanPhase,
                    progressFraction: progressFraction,
                    scannedBytes: analyzer.totalDiskScannedBytes,
                    itemsScanned: analyzer.itemsScanned,
                    scanStartDate: analyzer.scanStartDate,
                    scanDuration: analyzer.scanDuration,
                    totalBytes: analyzer.displayedTotalBytes,
                    itemCount: analyzer.folderItemCount,
                    volumeCapacity: volumeCapacity
                )
            } else if analyzer.isScanning {
                Spacer()
                ProgressView("Preparing scan…")
                Spacer()
            } else {
                Spacer()
                emptyStateView
                Spacer()
                if !collector.isEmpty { collectorDropArea(collectorBar) }
            }
        }
        .frame(
            minWidth: 900, idealWidth: 1100, maxWidth: .infinity,
            minHeight: 600, idealHeight: 720, maxHeight: .infinity
        )
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(
                    "Unmount",
                    systemImage: "eject",
                    action: requestUnmount
                )
                .keyboardShortcut("[", modifiers: .command)
                .help("Close this scan and return to disk selection")
                .confirmationDialog(
                    "Unmount \(rootName)?",
                    isPresented: $isShowingUnmountConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Unmount", role: .destructive, action: unmount)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This closes the scan and returns to disk selection. The disk stays mounted. OpenDisk AI may keep file names and sizes in its local cache for faster rescans.")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Largest Files", systemImage: "doc.text.magnifyingglass") {
                    search = DiskSearch(scope: .files, currentFolderOnly: analyzer.canSearchCurrentFolder, browse: true)
                    clearSelection()
                }
                .help("Show the largest files in this folder and its subfolders")
                .disabled(analyzer.needsFullDiskAccess)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                .keyboardShortcut("r", modifiers: .command)
                .help("Rescan the current folder")
            }
        }
        .onAppear {
            if quickLookKeyMonitor == nil {
                quickLookKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    handleQuickLookKey(event)
                }
            }
            Task { await analyzer.scanDirectory(rootPath) }
        }
        .task(id: rootPath) { await refreshVolumeCapacity() }
        .onChange(of: analyzer.isScanning) { _, isScanning in
            if !isScanning { Task { await refreshVolumeCapacity() } }
        }
        .onDisappear {
            if let quickLookKeyMonitor {
                NSEvent.removeMonitor(quickLookKeyMonitor)
                self.quickLookKeyMonitor = nil
            }
            quickLookURL = nil
            analyzer.cancelCurrentScan()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if analyzer.needsFullDiskAccess {
                Task { await analyzer.scanDirectory(rootPath) }
            }
        }
        .searchable(
            text: $search.query,
            isPresented: $searchPresented,
            placement: .toolbar,
            prompt: "Search by name or paste a path"
        )
        .onChange(of: search) {
            analyzer.updateSearch(search)
            if isSearchActive || analyzer.revealedFilePath == nil { clearSelection() }
        }
        .onChange(of: collector.pathSet, initial: true) { _, paths in
            analyzer.updateSearchExclusions(paths)
            selectedPaths = selectedPaths.filter { !paths.containsPathOrAncestor(of: $0) }
            if let anchor = selectionAnchor, paths.containsPathOrAncestor(of: anchor) { selectionAnchor = nil }
        }
        .onChange(of: currentPath) {
            if analyzer.revealedFilePath == nil { clearSelection() }
        }
        .onChange(of: analyzer.revealedFilePath) { previous, current in
            if let previous, current == nil {
                selectedPaths.remove(previous)
                if selectionAnchor == previous { selectionAnchor = nil }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: FileDragSource.filesMovedNotification)) { _ in
            refresh()
        }
        .onChange(of: analyzer.currentPath) { _, newPath in
            guard !newPath.isEmpty, newPath != currentPath else { return }
            if let index = breadcrumbs.firstIndex(of: newPath) {
                breadcrumbs.removeSubrange(index...)
            } else {
                breadcrumbs = []
            }
            currentPath = newPath
        }
        .environment(collector)
        .sheet(item: $review) { request in
            CollectorReviewSheet(review: request, collector: collector) {
                breadcrumbs = []
                currentPath = rootPath
                clearSelection()
                Task { await analyzer.scanDirectory(rootPath) }
            }
        }
        .background {
            Button("Undo Collect") { collector.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!collector.canUndo || searchPresented)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private func requestUnmount() {
        isShowingUnmountConfirmation = true
    }

    private func unmount() {
        dismiss()
    }

    private var isSearchActive: Bool {
        search.isActive
    }

    private func closeSearch() {
        searchPresented = false
        search = DiskSearch()
    }

    private var visibleItems: [FolderItem] {
        let items = isSearchActive ? analyzer.searchResults : analyzer.rootItems
        guard !collector.isEmpty else { return items }
        let collected = collector.pathSet
        if isSearchActive { return items.filter { !collected.containsPathOrAncestor(of: $0.path) } }
        if collected.containsPathOrAncestor(of: currentPath) { return [] }
        return items.filter { !collected.contains($0.path) }
    }

    private func clearSelection() {
        selectedPaths.removeAll()
        selectionAnchor = nil
    }

    private func selectionFiles(in items: [FolderItem]) -> [CollectedFile] {
        guard !selectedPaths.isEmpty else { return [] }
        return items.filter { selectedPaths.contains($0.path) }.map(CollectedFile.init)
    }

    @ViewBuilder
    private var listPane: some View {
        let items = visibleItems
        Group {
            if isSearchActive {
                SearchResultsView(
                    search: $search,
                    currentFolder: analyzer.canSearchCurrentFolder ? currentPath : nil,
                    hasUnreadableSubfolders: analyzer.hasUnreadableSubfolders,
                    items: items,
                    resultsVersion: analyzer.searchResultsVersion,
                    totalMatches: analyzer.searchTotalMatches,
                    isRunning: analyzer.isSearchRunning,
                    resultsArePartial: analyzer.searchResultsArePartial,
                    onClose: closeSearch,
                    selectedPaths: selectedPaths,
                    selectionFiles: selectionFiles(in: items),
                    onQuickLook: quickLook,
                    onOpen: handleRowTap
                )
            } else {
                VStack(spacing: 0) {
                    if !analyzer.cacheCandidates.isEmpty { cacheReview }
                    columnHeader
                    if analyzer.isOrdering && analyzer.rootItems.isEmpty {
                        ProgressView("Sorting \(analyzer.folderItemCount.formatted()) items…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if items.isEmpty && !analyzer.rootItems.isEmpty {
                        ContentUnavailableView("These items are in the Collector", systemImage: "tray",
                            description: Text("Remove them from the Collector to see them here again."))
                    } else {
                        ScanResultsView(
                            items: items,
                            revealPath: analyzer.revealedFilePath,
                            displayVersion: analyzer.displayVersion,
                            selectedPaths: selectedPaths,
                            selectionFiles: selectionFiles(in: items),
                            onQuickLook: quickLook,
                            onFolderTap: handleRowTap
                        )
                    }
                    if analyzer.isOrdering && !analyzer.rootItems.isEmpty {
                        ProgressView("Updating list…").controlSize(.small).padding(8)
                    } else if analyzer.canShowMore || analyzer.pageStart > 0 {
                        pagingControls(visibleCount: items.count)
                    }
                }
            }
        }
        .quickLookPreview(
            $quickLookURL,
            in: quickLookURL == nil ? [] : items.map { URL(fileURLWithPath: $0.path, isDirectory: $0.isDirectory) }
        )
    }

    private var cacheReview: some View {
        let collected = collector.pathSet
        let candidates = analyzer.cacheCandidates.filter { !collected.containsPathOrAncestor(of: $0.path) }
        return Button {
            review = CollectorReview(files: candidates, isDeletion: false)
        } label: {
            HStack {
                Label("Review caches and downloads", systemImage: "checklist")
                Spacer()
                Text("\(candidates.count) folder\(candidates.count == 1 ? "" : "s")").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .disabled(candidates.isEmpty)
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func pagingControls(visibleCount: Int) -> some View {
        HStack {
            Text("\(visibleCount.formatted()) of \(analyzer.folderItemCount.formatted()) shown")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if analyzer.pageStart > 0 {
                Button("Previous", action: analyzer.showPrevious)
            }
            if analyzer.canShowMore {
                Button("Show More", action: analyzer.showMore)
            }
            Button("Show All", action: analyzer.showAll)
        }
        .controlSize(.small)
        .padding(8)
        .background(.bar)
    }

    private func handleQuickLookKey(_ event: NSEvent) -> NSEvent? {
        guard review == nil, event.keyCode == 49, !event.isARepeat,
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        else { return event }
        if event.window?.firstResponder is NSTextView { return event }
        if quickLookURL != nil {
            quickLookURL = nil
            return nil
        }
        guard let target = quickLookTarget else { return event }
        quickLookURL = target
        centerQuickLookPanel()
        return nil
    }

    private func quickLook(_ item: FolderItem) {
        guard !item.path.hasPrefix("::") else { return }
        selectedPaths = [item.path]
        selectionAnchor = item.path
        quickLookURL = URL(fileURLWithPath: item.path)
        centerQuickLookPanel()
    }

    private func centerQuickLookPanel(attempts: Int = 10) {
        guard quickLookURL != nil else { return }
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(), panel.isVisible,
              let window = NSApp.mainWindow else {
            if attempts > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                    centerQuickLookPanel(attempts: attempts - 1)
                }
            }
            return
        }
        var frame = panel.frame
        frame.origin = NSPoint(
            x: window.frame.midX - frame.width / 2,
            y: window.frame.midY - frame.height / 2
        )
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = min(
                max(frame.origin.x, screen.minX),
                max(screen.minX, screen.maxX - frame.width)
            )
            frame.origin.y = min(
                max(frame.origin.y, screen.minY),
                max(screen.minY, screen.maxY - frame.height)
            )
        }
        panel.setFrame(frame, display: true)
    }

    private var quickLookTarget: URL? {
        let items = visibleItems
        if let selected = items.first(where: {
            selectedPaths.contains($0.path) && !$0.path.hasPrefix("::")
        }) {
            return URL(fileURLWithPath: selected.path)
        }
        if let anchor = selectionAnchor, !anchor.hasPrefix("::"),
           items.contains(where: { $0.path == anchor }) {
            return URL(fileURLWithPath: anchor)
        }
        return nil
    }

    @ViewBuilder
    private var columnHeader: some View {
        HStack(spacing: 0) {
            sortHeaderButton(.name, "Name")
            Spacer(minLength: 8)
            sortHeaderButton(.size, "Size")
        }
        .font(.caption)
        .fontWeight(.semibold)
        .foregroundStyle(.secondary)
        .padding(.leading, 40)
        .padding(.trailing, 20)
        .padding(.vertical, 5)
        .background(.bar)
        Divider()
    }

    private func sortHeaderButton(_ field: DiskAnalyzer.SortField, _ label: String) -> some View {
        Button {
            analyzer.sort(by: field)
            clearSelection()
        } label: {
            HStack(spacing: 3) {
                Text(label)
                Image(systemName: analyzer.sortAscending ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(analyzer.sortField == field ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func handleRowTap(_ item: FolderItem) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let selectable = !item.path.hasPrefix("::")

        if selectable && modifiers.contains(.shift) {
            let items = visibleItems
            if let anchor = selectionAnchor,
               let anchorIndex = items.firstIndex(where: { $0.path == anchor }),
               let clickedIndex = items.firstIndex(where: { $0.path == item.path }) {
                let range = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
                selectedPaths = Set(
                    items[range].map(\.path).filter { !$0.hasPrefix("::") }
                )
            } else {
                selectedPaths = [item.path]
                selectionAnchor = item.path
            }
            return
        }
        if selectable && modifiers.contains(.command) {
            if selectedPaths.contains(item.path) {
                selectedPaths.remove(item.path)
            } else {
                selectedPaths.insert(item.path)
            }
            selectionAnchor = item.path
            return
        }

        selectedPaths.removeAll()
        selectionAnchor = item.path
        if isSearchActive {
            openSearchResult(item)
        } else if item.isDirectory {
            navigateToFolder(item)
        } else if selectable {
            selectedPaths = [item.path]
        }
    }

    private func openSearchResult(_ item: FolderItem) {
        guard analyzer.openSearchResult(item) else { return }
        let destination = analyzer.currentPath
        if destination != currentPath {
            if let index = breadcrumbs.firstIndex(of: destination) {
                breadcrumbs.removeSubrange(index...)
            } else {
                breadcrumbs.append(currentPath)
            }
            currentPath = destination
        }
        closeSearch()
        if !item.isDirectory {
            selectedPaths = [item.path]
            selectionAnchor = item.path
        }
    }

    @ViewBuilder
    private var chartPane: some View {
        VStack(spacing: 0) {
            Group {
                if let chartRoot = analyzer.chartRoot {
                    RingsChartView(
                        root: chartRoot,
                        onSelectDirectory: navigateToPath,
                        onSelectCenter: goBack
                    )
                } else {
                    ProgressView("Building chart…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(8)

            collectorBar
        }
    }

    private func collectorDropArea(_ content: some View) -> some View {
        content
            .coordinateSpace(.collectorDrop)
            .onDrop(
                of: [.fileURL, .collectedFile],
                delegate: InAppFileDropDelegate(
                    onTargetChange: { isCollectorTargeted = $0 },
                    perform: handleCollectorDrop
                )
            )
    }

    private var collectorBar: some View {
        CollectorBar(collector: collector, isTargeted: isCollectorTargeted) {
            review = CollectorReview(files: collector.items, isDeletion: true)
        }
    }

    private func handleCollectorDrop(_ files: [CollectedFile], at location: CGPoint) -> Bool {
        if collector.draggingOut != nil {
            collector.resolveDragOut(droppedAt: location)
            return true
        }
        collector.flagDraggedProtected(nil)
        // The pathSet observer clears only selections that were actually queued.
        return collector.add(files)
    }

    private func refresh() {
        Task {
            await analyzer.scanDirectory(currentPath)
        }
    }

    private var progressFraction: Double? {
        guard totalUsedDiskSpace > 0 else { return nil }
        return min(1.0, Double(analyzer.totalDiskScannedBytes) / Double(totalUsedDiskSpace))
    }

    private func refreshVolumeCapacity() async {
        let path = rootPath
        volumeCapacity = await Task.detached(priority: .utility) {
            DeviceMonitor.volumeCapacity(ofPath: path)
        }.value
    }

    private var windowTitle: String {
        if currentPath == rootPath { return rootName }
        if currentPath.hasPrefix("::") { return String(currentPath.dropFirst(2)) }
        return (currentPath as NSString).lastPathComponent
    }

    private var windowSubtitle: String {
        analyzer.displayedTotalBytes > 0
            ? ByteFormatter.formatFileSize(analyzer.displayedTotalBytes)
            : ""
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if analyzer.needsFullDiskAccess {
            ContentUnavailableView {
                Label("Full Disk Access Required", systemImage: "exclamationmark.shield")
            } description: {
                Text("OpenDisk AI needs Full Disk Access to analyze your entire system. Turn it on in System Settings, then **quit and reopen OpenDisk AI**. macOS only applies the change to a freshly launched app.")
            } actions: {
                Button("Open System Settings") {
                    FullDiskAccess.openSystemSettings()
                }
                .buttonStyle(.borderedProminent)
                Button("Quit & Reopen") {
                    FullDiskAccess.relaunch()
                }
            }
        } else if analyzer.currentFolderIsIncomplete {
            ContentUnavailableView {
                Label("Couldn't Read This Location", systemImage: "lock.slash")
            } description: {
                Text("OpenDisk AI couldn’t finish reading this folder. Check that it’s available and you have permission to read it, then rescan.")
            } actions: {
                Button("Rescan") {
                    Task { await analyzer.scanDirectory(rootPath) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView(
                "Nothing to Show",
                systemImage: "folder",
                description: Text("This folder has no scanned items.")
            )
        }
    }

    private func navigateToFolder(_ item: FolderItem) {
        guard item.isDirectory else { return }
        guard showContents(of: item.path) else { return }
        breadcrumbs.append(currentPath)
        currentPath = item.path
    }

    private func goBack() {
        guard let previousPath = breadcrumbs.last else { return }
        guard showContents(of: previousPath) else { return }
        breadcrumbs.removeLast()
        currentPath = previousPath
    }

    private func navigateToPath(_ path: String) {
        guard path != currentPath else { return }
        guard showContents(of: path) else { return }
        if let index = breadcrumbs.firstIndex(of: path) {
            breadcrumbs.removeSubrange(index...)
        } else {
            breadcrumbs.append(currentPath)
        }
        currentPath = path
    }

    private func showContents(of path: String) -> Bool {
        if search.isActive { closeSearch() }
        if analyzer.navigateToPath(path) { return true }
        guard !analyzer.isScanning, !path.hasPrefix("::") else { return false }
        Task { await analyzer.scanDirectory(path) }
        return true
    }
}

#Preview {
    NavigationStack {
        DiskAnalysisView(rootPath: "/", totalUsedSpace: 500_000_000_000)
    }
}
