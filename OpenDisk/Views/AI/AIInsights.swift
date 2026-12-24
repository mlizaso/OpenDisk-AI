import SwiftUI
import UniformTypeIdentifiers

struct AIInsights: View {
    let workspace: AIWorkspace
    let panel: AIPanel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(panel.rawValue, systemImage: panel.icon)
                    .font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            switch panel {
            case .coverage: AICoverageView(workspace: workspace)
            case .projects: AIProjectsView(workspace: workspace)
            case .history: AIGrowthView(workspace: workspace)
            case .duplicates: AIDuplicateView(workspace: workspace)
            case .rules: AIKeepView(workspace: workspace)
            case .models: AIModelManager(items: workspace.allItems.filter { $0.kind == .models })
            }
        }
        .padding(24)
        .frame(width: 690, height: 560, alignment: .topLeading)
    }
}

private struct AICoverageView: View {
    let workspace: AIWorkspace
    @State private var exportError: String?

    var body: some View {
        HStack {
            Text(workspace.dockerStatus).foregroundStyle(.secondary)
            Spacer()
            Button("Add folder or drive…", systemImage: "folder.badge.plus", action: addRoots)
                .disabled(workspace.busy)
        }
        List {
            Section("Extra Mac locations · checked on the next scan") {
                if workspace.preferences.roots.isEmpty {
                    Text("Choose a project folder or external drive for read-only discovery.").foregroundStyle(.secondary)
                }
                ForEach(workspace.preferences.roots, id: \.self) { path in
                    HStack {
                        Text(verbatim: path).truncationMode(.middle)
                        Spacer()
                        Button("Forget") { workspace.preferences.roots.removeAll { $0 == path } }
                            .disabled(workspace.busy)
                    }
                }
            }
            if let error = workspace.dockerError { Text(error).foregroundStyle(.orange) }
            ForEach(workspace.targets) { target in
                Section {
                    if let report = workspace.reports[target] {
                        ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, warning in
                            Text(warning).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        ForEach(Array(report.coverage.enumerated()), id: \.offset) { _, record in
                            HStack(alignment: .firstTextBaseline) {
                                Text(record.state.rawValue.capitalized)
                                    .foregroundStyle(record.state == .checked ? Color.green :
                                                        record.state == .excluded ? .secondary : .orange)
                                    .frame(width: 86, alignment: .leading)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: record.path).textSelection(.enabled)
                                    Text(verbatim: record.detail).foregroundStyle(.secondary).font(.caption)
                                }
                            }
                        }
                        if report.coverage.isEmpty && report.warnings.isEmpty {
                            Text("Checked \(report.items.count) matching items.")
                        }
                    } else {
                        Text(workspace.scanning ? "Pending" : "Not checked")
                    }
                } header: {
                    HStack {
                        Text(verbatim: target.name)
                        Spacer()
                        if let date = workspace.checkedAt[target] { Text(date, style: .time) }
                        if target != .mac {
                            Button("Rescan") { workspace.retry(target) }.disabled(workspace.busy)
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        HStack {
            Text("Export includes platform, category, counts, sizes and completion status only.")
                .foregroundStyle(.secondary).font(.caption)
            Spacer()
            Button("Export summary…", systemImage: "square.and.arrow.up", action: export)
                .disabled(workspace.busy || workspace.reports.isEmpty)
        }
        if let exportError { Text(exportError).foregroundStyle(.red) }
    }

    private func addRoots() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add to scans"
        panel.message = "OpenDisk AI will look for recognizable AI data in these folders on future scans."
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path).filter { $0 != "/" }
        workspace.preferences.roots = Array(Set(workspace.preferences.roots + paths)).sorted()
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "OpenDisk-summary.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let report = AIShareReport(reports: Array(workspace.reports.values),
                                   incomplete: workspace.cancelled || !workspace.discovered ||
                                    workspace.reports.count != workspace.targets.count)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: url, options: .atomic)
            exportError = nil
        } catch { exportError = error.localizedDescription }
    }
}

private struct AIKeepView: View {
    let workspace: AIWorkspace

    var body: some View {
        let rules = workspace.preferences.keep
        Text("Control-click a result to protect its path or project from AI Cleanup. Project rules cover matching names and remember scratch paths even if worktrees change. Disk Analyzer has separate deletion controls.")
            .foregroundStyle(.secondary)
        if rules.projects.isEmpty && rules.locations.isEmpty {
            ContentUnavailableView("No saved exclusions", systemImage: "lock.open")
        } else {
            List {
                ForEach(rules.projects.sorted(), id: \.self) { name in
                    HStack {
                        Label(name, systemImage: "folder")
                        Spacer()
                        Button("Forget") { workspace.updateKeep { _ = $0.projects.remove(name) } }
                    }
                }
                ForEach(rules.locations.sorted { $0.id < $1.id }) { location in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: location.name)
                            Text(verbatim: location.path).font(.caption).textSelection(.enabled)
                        }
                        Spacer()
                        Button("Forget") { workspace.updateKeep { _ = $0.locations.remove(location) } }
                    }
                }
            }
        }
    }
}

private struct AIProjectsView: View {
    let workspace: AIWorkspace
    @State private var projects: [AIProject]?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Text("Project names come from folder layouts. Matching names across locations are grouped as a hint. Inspect paths before cleanup.")
            .foregroundStyle(.secondary)
        if let projects {
            if projects.isEmpty {
                ContentUnavailableView("No projects found", systemImage: "folder",
                                       description: Text("Try a deep scan or add project folders in Scan coverage."))
            }
            List(projects) { project in
                DisclosureGroup {
                    ForEach(project.groups) { group in
                        HStack {
                            Label(group.id.tool + " · " + group.id.kind.title, systemImage: group.id.kind.symbol)
                            Spacer()
                            Text(group.id.target.name).foregroundStyle(.secondary)
                            Text(ByteFormatter.formatFileSize(group.bytes)).monospacedDigit()
                        }
                    }
                    if let name = project.id {
                        HStack {
                            Button("View items") {
                                workspace.scope = .all
                                workspace.category = nil
                                workspace.search = ""
                                workspace.projectFilter = name
                                dismiss()
                            }
                            Button("Always keep this project") {
                                workspace.updateKeep { _ = $0.projects.insert(name) }
                            }.disabled(workspace.preferences.keep.projects.contains(name))
                        }
                    }
                } label: {
                    HStack {
                        Text(project.id ?? "Unassigned").fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        Text(project.latest, style: .date).font(.caption).foregroundStyle(.secondary)
                        Text(ByteFormatter.formatFileSize(project.bytes)).fontWeight(.semibold).monospacedDigit()
                    }
                }
            }
        } else {
            ProgressView().task {
                let items = workspace.allItems
                projects = await Task.detached { AIProject.make(from: items) }.value
            }
        }
    }
}

private struct AIGrowthView: View {
    let workspace: AIWorkspace
    @State private var days = 0

    var body: some View {
        if !workspace.preferences.trackHistory {
            ContentUnavailableView("History is off", systemImage: "clock",
                                   description: Text("Turn on local size history in Settings to compare future scans."))
        } else {
            Picker("Compare against", selection: $days) {
                Text("Previous scan").tag(0)
                Text("7 days ago").tag(7)
            }.pickerStyle(.segmented)
            Text("Compares complete scans with matching locations, scan mode and exclusions. Disconnected containers are omitted.").foregroundStyle(.secondary)
            List {
                ForEach(workspace.targets) { target in
                    Section(target.name) {
                        if let report = workspace.reports[target], AIHistory.complete(report),
                           let pair = workspace.preferences.history.comparison(key: workspace.historyKey(target), days: days),
                           pair.current.time == workspace.checkedAt[target] {
                            if let previous = pair.previous {
                                Text("\(previous.time.formatted()) → \(pair.current.time.formatted())")
                                    .font(.caption).foregroundStyle(.secondary)
                                growthRows(current: pair.current, previous: previous)
                            } else {
                                Text("Baseline recorded · \(ByteFormatter.formatFileSize(pair.current.bytes)). No earlier matching scan in this interval.")
                            }
                        } else {
                            Text("No comparable scan. Check scan coverage or run a new scan.").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func growthRows(current: AIHistory.Sample, previous: AIHistory.Sample) -> some View {
        let names = Set(current.tools.keys).union(previous.tools.keys)
        func delta(_ name: String) -> Int64 {
            (current.tools[name] ?? 0) - (previous.tools[name] ?? 0)
        }
        return ForEach(names.sorted { delta($0) > delta($1) }, id: \.self) { tool in
            HStack {
                Text(tool)
                Spacer()
                Text(ByteFormatter.formatFileSize(current.tools[tool] ?? 0))
                Text((delta(tool) > 0 ? "+" : "") + ByteFormatter.formatFileSize(delta(tool)))
                    .foregroundStyle(delta(tool) > 0 ? Color.orange : .secondary)
                    .frame(width: 115, alignment: .trailing)
            }.monospacedDigit()
        }
    }
}
