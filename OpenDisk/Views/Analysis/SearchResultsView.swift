import SwiftUI

struct SearchResultsView: View {
    @Binding var search: DiskSearch
    let currentFolder: String?
    let hasUnreadableSubfolders: Bool
    let items: [FolderItem]
    let resultsVersion: Int
    let totalMatches: Int
    let isRunning: Bool
    let resultsArePartial: Bool
    let onClose: () -> Void
    var selectedPaths: Set<String> = []
    var selectionFiles: [CollectedFile] = []
    var onQuickLook: ((FolderItem) -> Void)? = nil
    let onOpen: (FolderItem) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Picker("Search scope", selection: $search.scope) {
                ForEach(SearchScope.allCases) { scope in
                    if scope != .incomplete || hasUnreadableSubfolders || search.scope == .incomplete {
                        Text(scope.rawValue).tag(scope)
                    }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            HStack(spacing: 8) {
                if let currentFolder {
                    Picker("Location", selection: $search.currentFolderOnly) {
                        Text("Entire scan").tag(false)
                        Text("This folder").tag(true)
                    }
                    .labelsHidden()
                    .help("This folder includes all subfolders of \(currentFolder)")
                }
                Picker("Minimum size", selection: $search.minimumSize) {
                    Text("Any size").tag(Int64(0))
                    ForEach([10_000_000, 100_000_000, 1_000_000_000, 10_000_000_000] as [Int64], id: \.self) { size in
                        Text("\(ByteFormatter.formatFileSize(size))+").tag(size)
                    }
                }
                .labelsHidden()
                .help("Minimum size on disk")
                Spacer(minLength: 0)
                Button("Done", action: onClose)
            }
            .controlSize(.small)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            if !items.isEmpty {
                header
                Divider()
            }

            if items.isEmpty && isRunning {
                Spacer()
                ProgressView("Searching…")
                Spacer()
            } else if items.isEmpty && resultsArePartial {
                ContentUnavailableView("No matches yet", systemImage: "magnifyingglass",
                    description: Text("The scan is still running. New matches will appear here."))
            } else if items.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                    description: Text("Try a different name, size or location."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            FolderRowView(
                                item: item,
                                locationDetail: location(of: item),
                                isSelected: selectedPaths.contains(item.path),
                                selectionFiles: selectionFiles,
                                onQuickLook: onQuickLook
                            ) {
                                onOpen(item)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .task(id: resultsVersion) {
                    await FileIcon.prewarm(items.map(\.path))
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            if resultsArePartial {
                Text("· scan in progress, results may be incomplete")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if isRunning {
                ProgressView()
                    .controlSize(.mini)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private var summary: String {
        if totalMatches > items.count {
            return "Largest \(items.count) of \(totalMatches.formatted()) matches"
        }
        return totalMatches == 1
            ? "1 match · largest first"
            : "\(totalMatches.formatted()) matches · largest first"
    }

    private func location(of item: FolderItem) -> String {
        ((item.path as NSString).deletingLastPathComponent as NSString)
            .abbreviatingWithTildeInPath
    }
}
