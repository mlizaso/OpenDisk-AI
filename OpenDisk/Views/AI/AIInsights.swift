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
    @Environment(\.dismiss) private var dismiss
    @State private var exportError: String?
    @State private var filter = AICoverageSection.Filter.all
    @State private var query = ""

    var body: some View {
        @Bindable var preferences = workspace.preferences
        let sections = workspace.targets.compactMap { target in
            AICoverageSection(target: target, report: workspace.reports[target], filter: filter, query: query)
        }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let skipped = filter == .issues ? [] : workspace.skippedContainers.filter {
            AICoverageSection.matches($0, term: term)
        }
        HStack {
            Toggle("Include Docker in new scans", isOn: $preferences.includeDocker)
                .disabled(workspace.busy)
            Spacer()
            if workspace.scanning {
                ProgressView().controlSize(.small)
                Button("Stop scan", action: workspace.stop)
            } else if preferences.includeDocker && workspace.scanMode != .folders {
                Button("Refresh Docker", systemImage: "arrow.clockwise", action: workspace.refreshDocker)
                    .disabled(!workspace.canRefreshDocker)
                    .help("Find running containers again and keep the Mac results. Review or clear Docker selections first.")
            }
            Button("Add folder or drive…", systemImage: "folder.badge.plus", action: addRoots)
                .disabled(workspace.busy)
        }
        HStack {
            Picker("Coverage", selection: $filter) {
                ForEach(AICoverageSection.Filter.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            TextField("Find a location or reason", text: $query)
            if !query.isEmpty { Button("Clear") { query = "" }.buttonStyle(.link) }
        }
        List {
            if let warning = preferences.dockerWarning { Text(warning).foregroundStyle(.orange) }
            if let warning = preferences.folderWarning { Text(warning).foregroundStyle(.orange) }
            if workspace.scanMode == .folders {
                Text("Only added folders are included. Start a regular or deep scan to check the usual Mac locations and optional containers.")
                    .foregroundStyle(.secondary)
            } else if let included = workspace.scannedWithDocker, included != preferences.includeDocker {
                Label("Rescan to apply the Docker setting. Current results and selections are unchanged.",
                      systemImage: "info.circle").foregroundStyle(.secondary)
            }
            if filter == .all && query.isEmpty { extraLocations }
            if !skipped.isEmpty || (filter == .all && term.isEmpty && !preferences.pausedContainers.isEmpty) {
                skippedSection(skipped)
            }
            if !workspace.busy, workspace.reports[.mac] != nil, workspace.scanRoots != preferences.scanRoots {
                Label("Rescan to apply your folder changes. The current Mac results are unchanged.",
                      systemImage: "info.circle").foregroundStyle(.secondary)
            }
            if !workspace.busy && preferences.includeDocker && workspace.selection.values.contains(where: { $0.target != .mac }) {
                Text("Review or clear Docker selections before refreshing the container list.").foregroundStyle(.secondary)
            }
            if let error = workspace.dockerError { Text(error).foregroundStyle(.orange) }
            if workspace.cancelled {
                Text("Scan stopped. Retry unfinished locations or run a new scan.").foregroundStyle(.orange)
            }
            if sections.isEmpty && skipped.isEmpty && workspace.dockerError == nil && !workspace.cancelled
                && preferences.dockerWarning == nil && preferences.folderWarning == nil {
                Text(query.isEmpty && filter == .issues ? "No location warnings." : "No matching coverage entries.")
                    .foregroundStyle(.secondary)
            }
            ForEach(sections) { section in
                let target = section.target
                Section {
                    if let count = section.itemCount {
                        ForEach(section.warnings.indices, id: \.self) { index in
                            Text(verbatim: section.warnings[index]).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        ForEach(section.rows.indices, id: \.self) { index in
                            let record = section.rows[index]
                            HStack(alignment: .firstTextBaseline) {
                                Text(record.state.rawValue.capitalized)
                                    .foregroundStyle(record.state == .checked ? Color.green :
                                                        record.state == .excluded ? .secondary : .orange)
                                    .frame(width: 86, alignment: .leading)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: record.path).textSelection(.enabled)
                                    Text(verbatim: record.detail).foregroundStyle(.secondary).font(.caption)
                                }
                                if count > 0, let focus = AIResultFocus.location(for: target, coverage: record) {
                                    Spacer()
                                    Button("View files") {
                                        workspace.inspect(focus, in: .target(target))
                                        dismiss()
                                    }
                                    .buttonStyle(.link)
                                    .disabled(workspace.busy)
                                    .help("Show current results at or below this path")
                                }
                            }
                        }
                        if section.rows.isEmpty && section.warnings.isEmpty {
                            Text("Checked \(count) matching items.")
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
                            Button("Skip in scans") { workspace.pauseContainer(target) }
                                .disabled(!workspace.canPauseContainer(target))
                                .help("Hide these results and skip future scans of this container. Clear its selections first. The container keeps running.")
                        }
                        Button(target == .mac ? (workspace.scanMode == .folders ? "Rescan folders" : "Rescan Mac") : "Rescan") {
                            workspace.retry(target)
                        }
                            .disabled(!workspace.canRetry(target))
                            .help(target == .mac ? "Refresh this Mac after clearing any Mac selections. Docker results stay in place." :
                                    "Refresh this container and recheck its selected items.")
                    }
                }
            }
        }
        .listStyle(.inset)
        HStack {
            Text("Exports scan mode, Docker status, coverage counts and category totals by platform. No paths or names.")
                .foregroundStyle(.secondary).font(.caption)
            Spacer()
            Button("Export summary…", systemImage: "square.and.arrow.up", action: export)
                .disabled(workspace.busy || workspace.reports.isEmpty)
        }
        if let exportError { Text(exportError).foregroundStyle(.red) }
    }

    private func skippedSection(_ targets: [AITarget]) -> some View {
        let preferences = workspace.preferences
        return Section("Skipped containers") {
            ForEach(targets) { target in
                HStack {
                    Label(target.name, systemImage: "shippingbox").lineLimit(1)
                    Text(String(target.id.prefix(12))).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if preferences.isPaused(target) {
                        Button("Include next time") { preferences.resume(target) }
                            .disabled(workspace.busy)
                    } else {
                        Text("Refresh Docker to include").foregroundStyle(.secondary)
                    }
                }
            }
            if !preferences.pausedContainers.isEmpty && query.isEmpty {
                HStack {
                    Text("Skips follow container IDs across renames, including stopped containers.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear all skips (\(preferences.pausedContainers.count))") {
                        preferences.resumeAllContainers()
                    }.disabled(workspace.busy)
                }
            }
        }
    }

    private var extraLocations: some View {
        Section("Extra Mac locations · checked on the next scan") {
            if workspace.preferences.roots.isEmpty {
                Text("Choose a project folder or external drive for read-only discovery.").foregroundStyle(.secondary)
            } else {
                HStack {
                    Button("Scan added folders only", systemImage: "folder.badge.magnifyingglass") {
                        workspace.scanFolders()
                        dismiss()
                    }.disabled(!workspace.canScanFolders)
                    Text(workspace.preferences.scanRoots.isEmpty ? "Check at least one folder to scan." :
                        workspace.selection.isEmpty ? "Read-only. Skips other Mac locations and Docker." :
                            "Review or clear your selection first.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Uncheck a folder to pause it. Its files can still appear through another location or a deep scan.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(workspace.preferences.roots, id: \.self) { path in
                HStack {
                    Toggle(isOn: Binding(
                        get: { !workspace.preferences.pausedRoots.contains(path) },
                        set: { workspace.preferences.includeRoot(path, enabled: $0) }
                    )) {
                        Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path)
                    }.toggleStyle(.checkbox).disabled(workspace.busy)
                    Spacer()
                    Button("Forget") { workspace.preferences.roots.removeAll { $0 == path } }
                        .disabled(workspace.busy)
                }
            }
        }
    }

    private func addRoots() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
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
        let report = workspace.shareReport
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
    @State private var resetting = false

    var body: some View {
        let rules = workspace.preferences.keep
        if rules.isUnreadable {
            ContentUnavailableView {
                Label("Saved rules couldn’t be read", systemImage: "lock.fill")
            } description: {
                Text("All AI Cleanup items are protected. Retry after reopening OpenDisk AI, or reset the saved rules and add them again.")
            } actions: {
                Button("Reset saved rules…", role: .destructive) { resetting = true }
                    .disabled(workspace.busy)
                    .confirmationDialog("Clear unreadable Always keep rules?", isPresented: $resetting) {
                        Button("Clear saved rules", role: .destructive) { workspace.resetUnreadableKeepRules() }
                    } message: {
                        Text("Previously protected items may become selectable. This does not remove any files.")
                    }
            }
        } else {
            HStack {
                Text("Protect files and folders from AI Cleanup. Disk Analyzer has separate deletion controls.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add files or folders…", systemImage: "lock", action: chooseLocations)
                    .disabled(workspace.busy)
            }
            if rules.projects.isEmpty && rules.locations.isEmpty {
                ContentUnavailableView("No saved exclusions", systemImage: "lock.open",
                    description: Text("Choose Mac paths here or Control-click a result to protect its path or project."))
            } else {
                List {
                    if !rules.projects.isEmpty {
                        Section("Projects · includes remembered scratch paths") {
                            ForEach(rules.projects.sorted(), id: \.self) { name in
                                let paths = rules.scratchPaths?[name] ?? []
                                HStack {
                                    if paths.isEmpty {
                                        Label(name, systemImage: "folder")
                                    } else {
                                        DisclosureGroup("\(name) · \(paths.count)") {
                                            ForEach(paths.sorted { $0.id < $1.id }) { location in
                                                savedPath(location)
                                            }
                                        }
                                    }
                                    Spacer()
                                    Button("Forget") { workspace.updateKeep { _ = $0.projects.remove(name) } }
                                }
                            }
                        }
                    }
                    if !rules.locations.isEmpty {
                        Section("Files and folders") {
                            ForEach(rules.locations.sorted { $0.id < $1.id }) { location in
                                HStack {
                                    savedPath(location)
                                    Spacer()
                                    Button("Forget") { workspace.updateKeep { _ = $0.locations.remove(location) } }
                                }
                            }
                        }
                    }
                }
                .disabled(workspace.busy)
            }
        }
    }

    private func savedPath(_ location: AIKeepRules.Location) -> some View {
        let name = workspace.targets.first { $0.id == location.targetID }?.name ?? location.name
        return VStack(alignment: .leading) {
            HStack {
                Text(verbatim: name)
                if location.targetID != AITarget.mac.id {
                    Text(verbatim: String(location.targetID.prefix(12))).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(verbatim: location.path).font(.caption).textSelection(.enabled)
        }
    }

    private func chooseLocations() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = "Always keep"
        panel.message = "AI Cleanup will protect these paths, their contents and any listed folders that contain them."
        if panel.runModal() == .OK { workspace.keepMacLocations(panel.urls) }
    }
}

private struct AIProjectsView: View {
    let workspace: AIWorkspace
    @State private var projects: [AIProject]?
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Text("Project names come from folder layouts. Matching names across locations are grouped as a hint. Inspect paths before cleanup.")
            .foregroundStyle(.secondary)
        if let projects {
            var search = AIItemSearch(query)
            let shown = projects.filter { search.matches($0) }
            if !projects.isEmpty {
                HStack {
                    TextField("Find a project, tool or location", text: $query)
                        .textFieldStyle(.roundedBorder)
                    if !query.isEmpty { Button("Clear") { query = "" }.buttonStyle(.link) }
                    Text("\(shown.count) of \(projects.count) projects")
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if projects.isEmpty {
                ContentUnavailableView("No projects found", systemImage: "folder",
                                       description: Text("Try a deep scan or add project folders in Scan coverage."))
            } else if shown.isEmpty {
                ContentUnavailableView("No matching projects", systemImage: "magnifyingglass")
            }
            List(shown) { project in
                DisclosureGroup {
                    ForEach(project.groups) { group in
                        HStack {
                            Label(group.id.tool + " · " + group.id.kind.title, systemImage: group.id.kind.symbol)
                            Spacer()
                            Text(group.id.target.name).foregroundStyle(.secondary)
                            Text(ByteFormatter.formatFileSize(group.bytes)).monospacedDigit()
                            Button("View source") {
                                workspace.inspect(.projectSource(project.id, group.id), in: .target(group.id.target))
                                dismiss()
                            }.buttonStyle(.link)
                        }
                    }
                    HStack {
                        Button("View items") {
                            workspace.inspect(.project(project.id))
                            dismiss()
                        }
                        if let name = project.id {
                            Button("Always keep this project") {
                                workspace.updateKeep { _ = $0.projects.insert(name) }
                            }.disabled(workspace.preferences.keep.isUnreadable || workspace.preferences.keep.projects.contains(name))
                        }
                    }.buttonStyle(.borderless)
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
    private enum Page { case tools, files, projects }
    let workspace: AIWorkspace
    @State private var days = 0
    @State private var page = Page.tools
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if !workspace.preferences.trackHistory {
            ContentUnavailableView("History is off", systemImage: "clock",
                                   description: Text("Turn on local size history in Settings to compare future scans."))
        } else {
            Picker("Growth details", selection: $page) {
                Text("Tool history").tag(Page.tools)
                Text("File changes").tag(Page.files)
                Text("Project changes").tag(Page.projects)
            }.pickerStyle(.segmented)
            if page == .tools {
                toolHistory
            } else {
                AIFileChangesView(workspace: workspace, byProject: page == .projects).id(page)
            }
        }
    }

    @ViewBuilder
    private var toolHistory: some View {
        Group {
            Picker("Compare against", selection: $days) {
                Text("Previous scan").tag(0)
                Text("1 day ago").tag(1)
                Text("7 days ago").tag(7)
                Text("14 days ago").tag(14)
            }.pickerStyle(.segmented)
            Text("Uses the latest saved reading at or before the chosen interval. Only complete scans with matching locations, mode and exclusions are compared.")
                .foregroundStyle(.secondary).font(.callout)
            List {
                ForEach(workspace.targets) { target in
                    Section(target.name) {
                        if let report = workspace.reports[target], AIHistory.complete(report),
                           let pair = workspace.preferences.history.comparison(key: workspace.historyKey(target), days: days),
                           pair.current.time == workspace.checkedAt[target] {
                            if pair.readings.count > 1 {
                                AIGrowthChart(comparison: pair)
                            }
                            if let previous = pair.previous {
                                Text("\(previous.time.formatted()) → \(pair.current.time.formatted())")
                                    .font(.caption).foregroundStyle(.secondary)
                                growthRows(target: target, current: pair.current, previous: previous)
                            } else if pair.readings.count == 1 {
                                Text("Baseline recorded · \(ByteFormatter.formatFileSize(pair.current.bytes)). Scan again to see changes.")
                            } else {
                                Text("No saved reading that far back. Choose a shorter interval.").foregroundStyle(.secondary)
                            }
                        } else {
                            Text("No comparable scan. Check scan coverage or run a new scan.").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func growthRows(target: AITarget, current: AIHistory.Sample, previous: AIHistory.Sample) -> some View {
        let names = Set(current.tools.keys).union(previous.tools.keys)
        func delta(_ name: String) -> Int64 {
            (current.tools[name] ?? 0) - (previous.tools[name] ?? 0)
        }
        return ForEach(names.sorted { delta($0) == delta($1) ? $0 < $1 : delta($0) > delta($1) }, id: \.self) { tool in
            HStack {
                Text(tool)
                Spacer()
                if current.tools[tool] != nil {
                    Button("View items") {
                        workspace.inspect(.tool(tool), in: .target(target))
                        dismiss()
                    }.buttonStyle(.link)
                }
                Text(ByteFormatter.formatFileSize(current.tools[tool] ?? 0))
                Text((delta(tool) > 0 ? "+" : "") + ByteFormatter.formatFileSize(delta(tool)))
                    .foregroundStyle(delta(tool) > 0 ? Color.orange : .secondary)
                    .frame(width: 115, alignment: .trailing)
            }.monospacedDigit()
        }
    }
}
