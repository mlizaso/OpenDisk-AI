import SwiftUI

struct CollectorReview: Identifiable {
    let id = UUID()
    let files: [CollectedFile]
    let isDeletion: Bool
}

struct CollectorReviewSheet: View {
    let review: CollectorReview
    let collector: Collector
    let onDeleted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String>
    @State private var checking: Bool
    @State private var unavailable = Set<String>()
    @State private var confirming = false
    @State private var started = false

    init(review: CollectorReview, collector: Collector, onDeleted: @escaping () -> Void) {
        self.review = review
        self.collector = collector
        self.onDeleted = onDeleted
        _selected = State(initialValue: CleanableCacheCatalog.defaultSelection(in: review.files))
        _checking = State(initialValue: review.isDeletion && review.files.contains(where: \.isDirectory))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if started, let progress = collector.deletionProgress {
                ProgressView(value: Double(progress.completed), total: Double(progress.total)) {
                    Text("Deleting \(progress.currentName)…").lineLimit(1)
                }
                Text("\(progress.completed) of \(progress.total)").foregroundStyle(.secondary)
            } else if started, let result = collector.deletionResult {
                results(result)
            } else {
                selection
            }
        }
        .padding(20)
        .frame(width: 600, height: 460)
        .interactiveDismissDisabled(collector.deletionProgress != nil)
        .task(id: review.id) {
            guard checking else { return }
            unavailable = await collector.incompleteFolders(in: review.files)
            selected.subtract(unavailable)
            checking = false
        }
    }

    private var selection: some View {
        let files = review.files.filter { selected.contains($0.path) }
        let estimate = ByteFormatter.formatFileSize(collector.estimatedBytes(for: files))
        return VStack(alignment: .leading, spacing: 12) {
            Text(review.isDeletion ? "Review permanent deletion" : "Review caches and downloads")
                .font(.title2.bold())
            Text(review.isDeletion
                ? "Selected files and entire folders will be permanently deleted. Unchecked items stay in the Collector."
                : "These folders are already counted in the scan. Apps can rebuild caches. Models and other downloads may be costly or unavailable to download again.")
                .fixedSize(horizontal: false, vertical: true)
            List(review.files) { file in
                Toggle(isOn: Binding(
                    get: { selected.contains(file.path) },
                    set: { checked in
                        if checked { selected.insert(file.path) } else { selected.remove(file.path) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(verbatim: file.name).fontWeight(.medium).lineLimit(1)
                            Spacer()
                            Text(file.formattedSize).monospacedDigit()
                        }
                        if unavailable.contains(file.path) {
                            Text("Folder changed or could not be checked. Remove it from the Collector and rescan.")
                                .font(.caption).foregroundStyle(.orange)
                        } else if let kind = CleanableCacheCatalog.kind(for: file) {
                            Text(kind == .cache ? kind.rawValue : "\(kind.rawValue) · may require downloading again")
                                .font(.caption)
                                .foregroundStyle(kind == .cache ? Color.secondary : .orange)
                        }
                        Text(verbatim: file.path.debugDescription)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(unavailable.contains(file.path))
                .padding(.vertical, 4)
            }
            Text("Shared files, snapshots and other disk activity can affect free space.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if checking {
                    ProgressView().controlSize(.small)
                    Text("Checking folder contents…")
                } else {
                    Text("\(files.count) of \(review.files.count) selected · \(estimate) estimated")
                        .monospacedDigit()
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if review.isDeletion {
                    Button("Delete…", role: .destructive) { confirming = true }
                        .disabled(checking || files.isEmpty)
                        .confirmationDialog(
                            "Permanently delete \(files.count) selected item\(files.count == 1 ? "" : "s")?",
                            isPresented: $confirming, titleVisibility: .visible
                        ) {
                            Button("Delete Permanently", role: .destructive) {
                                let paths = selected
                                Task {
                                    started = true
                                    await collector.deleteAll(includedPaths: paths)
                                    onDeleted()
                                }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This bypasses the Trash and can’t be undone.")
                        }
                } else {
                    Button("Add to Collector") {
                        collector.add(files)
                        dismiss()
                    }
                    .disabled(files.isEmpty)
                }
            }
        }
    }

    private func results(_ result: Collector.Result) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Collector results").font(.title2.bold())
            Text("\(result.deletedCount) deleted · \(result.failures.count) need attention")
            Text("Estimated space from deleted items · \(ByteFormatter.formatFileSize(result.estimatedBytes))")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(result.volumes, id: \.path) { volume in
                        if let before = volume.before, let after = volume.after, let delta = volume.delta {
                            Text("Free space on \(volume.path) · \(ByteFormatter.formatFileSize(before)) → \(ByteFormatter.formatFileSize(after))")
                            Text("Observed change · \(delta > 0 ? "+" : "")\(ByteFormatter.formatFileSize(delta))")
                                .fontWeight(.medium)
                        } else {
                            Text("Free space change unavailable for \(volume.path)")
                        }
                    }
                    Text("Snapshots, shared storage and other activity can delay or offset a change in free space.")
                        .foregroundStyle(.secondary)
                    ForEach(result.failures, id: \.path) { failure in
                        Divider()
                        Text(verbatim: failure.path.debugDescription).font(.body.monospaced())
                        Text(verbatim: failure.error).foregroundStyle(.secondary)
                        Text(failure.needsReview
                             ? "Removed from Collector. Select it again after the rescan to retry."
                             : "Kept in Collector. Review it again to retry.")
                            .font(.callout)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
