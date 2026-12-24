import SwiftUI

struct AIFileChangesView: View {
    let workspace: AIWorkspace
    let byProject: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var comparison: AIPinnedScan.Result?
    @State private var query = ""
    @State private var filter: AIPinnedScan.Change?

    var body: some View {
        if let pin = workspace.preferences.history.pinned {
            HStack {
                Label("Pinned \(pin.pinnedAt.formatted())", systemImage: "pin.fill")
                    .fontWeight(.medium)
                Text(pin.mode.title).foregroundStyle(.secondary)
                Spacer()
                Button("Unpin") {
                    workspace.preferences.history.pinned = nil
                    comparison = nil
                    query = ""
                    filter = nil
                }
            }
            Group {
                if let comparison {
                    details(comparison)
                } else {
                    ProgressView(byProject ? "Comparing projects…" : "Comparing paths…")
                }
            }
            .task(id: pin.id) {
                let result = try? await pin.compare(with: workspace.comparisonLocations, byProject: byProject)
                if !Task.isCancelled { comparison = result }
            }
        } else {
            let count = workspace.comparisonLocations.count
            ContentUnavailableView {
                Label("Compare two scans", systemImage: "arrow.left.arrow.right")
            } description: {
                Text("Pin this inventory, then rescan the same locations to compare paths or projects. The pin stays in memory until you unpin it, turn off history or quit.")
                if count == 0 {
                    Text("Complete a scan first. Check Scan coverage for any unfinished locations.")
                } else if count < workspace.targets.count {
                    Text("Only \(count) of \(workspace.targets.count) locations have a complete scan.")
                }
            } actions: {
                Button("Pin current scan", systemImage: "pin", action: workspace.pinScan)
                    .buttonStyle(.borderedProminent)
                    .disabled(count == 0)
            }
        }
    }

    @ViewBuilder
    private func details(_ result: AIPinnedScan.Result) -> some View {
        if !result.unavailable.isEmpty {
            Label("Skipped \(result.unavailable.count) unavailable, incomplete or differently scoped locations.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary).font(.callout)
                .help(result.unavailable.joined(separator: "\n"))
        }
        if result.compared == 0 {
            ContentUnavailableView("Waiting for a matching scan", systemImage: "arrow.clockwise",
                description: Text("Rescan with the same mode, locations and exclusions. Missing containers are never counted as empty."))
        } else {
            let rows = result.matching(filter, query: query)
            let projects = result.matchingProjects(filter, query: query)
            let shown = byProject ? projects.count : rows.count
            let total = byProject ? result.projects.count : result.rows.count
            HStack {
                Text("All compared locations").fontWeight(.medium)
                Text(ByteFormatter.formatFileSize(result.beforeBytes))
                Image(systemName: "arrow.right").accessibilityLabel("Now")
                Text(ByteFormatter.formatFileSize(result.afterBytes))
                Spacer()
                Text(result.netBytes == 0 ? "No net change" :
                     (result.netBytes > 0 ? "+" : "") + ByteFormatter.formatFileSize(result.netBytes))
                    .monospacedDigit().fontWeight(.semibold)
                    .foregroundStyle(result.netBytes > 0 ? Color.orange : .secondary)
            }.font(.callout)
            HStack {
                Picker("Changes", selection: $filter) {
                    Text("All changes").tag(AIPinnedScan.Change?.none)
                    ForEach(AIPinnedScan.Change.allCases, id: \.self) { change in
                        Text(change.rawValue).tag(Optional(change))
                    }
                }.labelsHidden().frame(width: 165)
                TextField(byProject ? "Find a project or location" : "Find a path, tool or container", text: $query)
                    .textFieldStyle(.roundedBorder)
                if !query.isEmpty { Button("Clear") { query = "" }.buttonStyle(.link) }
                if !byProject {
                    Button("View current items") {
                        let ids = Set(rows.lazy.filter(\.current).map(\.id))
                        guard !ids.isEmpty else { return }
                        workspace.inspect(.changes(ids))
                        dismiss()
                    }
                    .disabled(!rows.contains(where: \.current) || workspace.busy)
                    .help("Inspect matching items still in the inventory without selecting them")
                }
            }
            HStack {
                Text("\(shown) of \(total) changes")
                Spacer()
                Text("\(result.compared) locations compared")
                if result.waiting > 0 { Text("· \(result.waiting) awaiting rescan") }
            }.font(.caption).foregroundStyle(.secondary)
            if shown == 0 {
                let empty = byProject ? "No project size changes" : "No path or size changes"
                ContentUnavailableView(total == 0 ? empty : "No matching changes",
                                       systemImage: total == 0 ? "equal.circle" : "magnifyingglass")
            } else if byProject {
                List(projects) { project in projectRow(project) }.listStyle(.inset)
            } else {
                List(rows) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(row.change.rawValue).fontWeight(.medium)
                                Text(verbatim: "\(row.item.target.name) · \(row.item.tool)")
                                    .foregroundStyle(.secondary)
                            }
                            Text(verbatim: row.item.path).font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled).help(row.item.path)
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            Text((row.delta > 0 ? "+" : "") + ByteFormatter.formatFileSize(row.delta))
                                .monospacedDigit().foregroundStyle(row.delta > 0 ? Color.orange : .secondary)
                            if row.current, let before = row.before {
                                Text("\(ByteFormatter.formatFileSize(before)) → \(ByteFormatter.formatFileSize(row.item.bytes))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.fixedSize()
                    }
                }.listStyle(.inset)
            }
            Text(byProject ?
                 "Names group related paths within each location. A shared file counts toward one project and may move between projects." :
                 "Totals include all compared paths and count hard links once. A renamed path appears under both New and No longer listed.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func projectRow(_ project: AIPinnedScan.Project) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: project.name ?? "Unassigned").fontWeight(.semibold)
                Text(verbatim: "\(project.target.name) · \(project.change.rawValue)")
                    .font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text((project.delta > 0 ? "+" : "") + ByteFormatter.formatFileSize(project.delta))
                    .monospacedDigit().foregroundStyle(project.delta > 0 ? Color.orange : .secondary)
                if let before = project.before, let after = project.after {
                    Text("\(ByteFormatter.formatFileSize(before)) → \(ByteFormatter.formatFileSize(after))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.fixedSize()
            if project.after != nil {
                Button("View items") {
                    workspace.inspect(.project(project.name), in: .target(project.target))
                    dismiss()
                }
                .buttonStyle(.link).disabled(workspace.busy)
                .accessibilityLabel("View \(project.name ?? "unassigned") items on \(project.target.name)")
            }
        }
    }
}
