import SwiftUI

struct AIItemList: View {
    @Bindable var workspace: AIWorkspace
    let results: AIResults?
    @State private var expanded = Set<AIGroup.ID>()
    @State private var inspecting: String?
    @State private var planning = false
    @FocusState private var searching: Bool

    var body: some View {
        @Bindable var preferences = workspace.preferences
        let groups = results?.groups ?? []
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Results").font(.system(size: 17, weight: .semibold))
                if let focus = workspace.focus {
                    Button { workspace.focus = nil } label: {
                        Label(focus.title, systemImage: "xmark.circle").lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .help("Clear \(focus.title) and resume saved filters")
                }
                if let filter = workspace.category {
                    Button {
                        workspace.category = nil
                    } label: {
                        HStack(spacing: 6) {
                            Text(filter.title)
                            Image(systemName: "xmark").font(.caption2)
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(filter.color.opacity(0.13), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Menu {
                    Picker("Sort results", selection: $preferences.sort) {
                        ForEach(AIResultSort.allCases, id: \.self) { sort in Text(sort.rawValue).tag(sort) }
                    }
                } label: {
                    Label("Sort results", systemImage: "arrow.up.arrow.down")
                }
                .labelStyle(.iconOnly)
                .fixedSize()
                .help("Sort sources and their items · \(workspace.preferences.sort.rawValue)")
                if workspace.focus == nil {
                    Button {
                        planning.toggle()
                    } label: {
                        Label(preferences.plan.filterTitle, systemImage: "line.3.horizontal.decrease.circle")
                            .lineLimit(1)
                    }
                    .popover(isPresented: $planning) {
                        AIPlanner(preferences: preferences, tools: Set(workspace.allItems.map(\.tool)).sorted())
                    }
                } else if preferences.plan != AIPlan() {
                    Button("Resume filters") { workspace.focus = nil }
                        .help("Saved filters are paused while inspecting these items.")
                }
                HStack(spacing: 7) {
                    Button("Search items", systemImage: "magnifyingglass") { searching = true }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                        .keyboardShortcut("f")
                    TextField("Search items", text: $workspace.search)
                        .focused($searching)
                        .textFieldStyle(.plain)
                        .help("Search paths, tools, categories, projects or containers. Quote a phrase or start with ~/ for a path in your Mac home folder.")
                    if !workspace.search.isEmpty {
                        Button { workspace.search = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: 175, height: 29)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.07)))
            }
            .padding(.bottom, 14)
            if results == nil {
                ProgressView().frame(maxHeight: .infinity)
            } else if groups.isEmpty {
                VStack {
                    Text("No items match these filters.")
                    Button(workspace.focus == nil ? "Clear filters" : "Leave focused results") {
                        if workspace.focus == nil { preferences.plan = AIPlan() }
                        workspace.search = ""
                        workspace.category = nil
                        workspace.focus = nil
                    }
                }.frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 12) {
                    Text("Source").padding(.leading, 54)
                    Spacer()
                    Text("Location").frame(width: 145, alignment: .leading)
                    Text("Items").frame(width: 65, alignment: .trailing)
                    Text("Size").frame(width: 94, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 7)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(groups) { group in
                            groupRow(group)
                            if expanded.contains(group.id) {
                                ForEach(group.items) { item in
                                    itemRow(item)
                                }
                            }
                            Divider()
                        }
                    }
                }
                .id(workspace.scope)
            }
        }
        .onChange(of: workspace.scope) { expanded.removeAll() }
    }

    private func groupRow(_ group: AIGroup) -> some View {
        let key = group.id
        let available = results?.eligible[key] ?? []
        let selected = workspace.selection.isEmpty ? 0 : available.lazy.filter { workspace.selection[$0.id] != nil }.count
        let open = expanded.contains(key)
        func selectGroup(_ enabled: Bool) {
            if let results { workspace.selectVisible(results, group: key, enabled: enabled) }
        }
        return HStack(spacing: 10) {
            if available.isEmpty {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary).frame(width: 16)
                    .help("All items in this group are protected. Expand to see why.")
            } else if selected > 0 && selected < available.count {
                Button {
                    selectGroup(true)
                } label: {
                    Image(systemName: "minus.square.fill").foregroundStyle(.indigo).font(.system(size: 15))
                }
                .accessibilityLabel("Partially selected. Select remaining items")
                .buttonStyle(.plain).frame(width: 16).disabled(workspace.busy)
                .help("Select remaining items. Control-click to clear this group.")
                .contextMenu {
                    Button("Clear visible group") { selectGroup(false) }
                }
            } else {
                Toggle("Select eligible \(key.tool) \(key.kind.title)", isOn: Binding(
                    get: { selected == available.count },
                    set: { selectGroup($0) }
                ))
                .toggleStyle(.checkbox).labelsHidden()
                .accessibilityIdentifier("select-group-\(key.kind.rawValue)")
                .frame(width: 16)
                .disabled(workspace.busy)
                .help("Select \(available.count) eligible items • \(ByteFormatter.formatFileSize(available.totalBytes))")
            }
            Button {
                if open { expanded.remove(key) } else { expanded.insert(key) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 14)
                    Image(systemName: key.kind.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(key.kind.color)
                        .frame(width: 32, height: 32)
                        .background(key.kind.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(key.tool).fontWeight(.semibold)
                        HStack(spacing: 5) {
                            Text(key.kind.title).foregroundStyle(.secondary)
                            if selected > 0 {
                                Text("· \(selected) selected").foregroundStyle(.indigo)
                            }
                        }.font(.system(size: 11))
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                    Label(key.target.name, systemImage: key.target == .mac ? "laptopcomputer" : "cube")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(width: 145, alignment: .leading)
                    Text(group.items.count.formatted())
                        .foregroundStyle(.secondary)
                        .frame(width: 65, alignment: .trailing)
                    Text(ByteFormatter.formatFileSize(group.bytes))
                        .fontWeight(.semibold).frame(width: 94, alignment: .trailing)
                }
                .frame(height: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(key.kind.detail)
        }
        .monospacedDigit()
        .padding(.horizontal, 8)
        .hoverHighlight()
    }

    private func itemRow(_ item: AIItem) -> some View {
        let reason = workspace.protection(item, at: results?.evaluatedAt ?? .now)
        return HStack(spacing: 10) {
            if let reason {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                    .frame(width: 16).help(reason)
            } else {
                Toggle("Select \(item.path)", isOn: Binding(
                    get: { workspace.selection[item.id] != nil },
                    set: { workspace.select([item], enabled: $0) }
                )).toggleStyle(.checkbox).labelsHidden().frame(width: 16)
                    .disabled(workspace.busy)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: (item.path as NSString).lastPathComponent)
                    .fontWeight(.medium)
                Text(verbatim: item.path)
                    .font(.caption).foregroundStyle(.secondary)
                if let reason {
                    Text(reason).font(.caption).foregroundStyle(.orange)
                }
            }
            .lineLimit(1).truncationMode(.middle)
            .help(item.path + "\n" + item.matchExplanation)
            Spacer(minLength: 0)
            Button {
                inspecting = item.id
            } label: {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Inspect \(item.path)")
            .help(item.matchExplanation)
            .popover(isPresented: Binding(
                get: { inspecting == item.id },
                set: { if !$0 && inspecting == item.id { inspecting = nil } }
            )) {
                details(item, reason: reason)
            }
            if item.target == .mac {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("Reveal in Finder")
            }
            Text(item.modified, format: .dateTime.month().day().year())
                .font(.caption).foregroundStyle(.secondary)
                .help(item.modified.formatted())
            Text(ByteFormatter.formatFileSize(item.bytes)).monospacedDigit()
                .frame(width: 94, alignment: .trailing)
        }
        .padding(.leading, 36).padding(.trailing, 8).padding(.vertical, 8)
        .background(.primary.opacity(0.018))
        .contextMenu {
            Button("Always keep this path") {
                workspace.updateKeep { _ = $0.locations.insert(.init(item)) }
            }.disabled(workspace.busy || workspace.preferences.keep.isUnreadable ||
                       workspace.preferences.keep.locations.contains(.init(item)))
            if let project = item.projectName {
                Button("Always keep project “\(project)”") {
                    workspace.updateKeep { _ = $0.projects.insert(project) }
                }.disabled(workspace.busy || workspace.preferences.keep.isUnreadable ||
                           workspace.preferences.keep.projects.contains(project))
            }
            Button("Copy path") { copyPath(item) }
        }
    }

    private func details(_ item: AIItem, reason: String?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(item.tool + " · " + item.kind.title, systemImage: item.kind.symbol)
                .font(.headline)
            ScrollView {
                Text(verbatim: item.path)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 74)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                detail("Location", item.target.name)
                if item.target != .mac {
                    detail("Container", String(item.target.id.prefix(12)))
                    if let image = item.target.image { detail("Image", image) }
                }
                if let project = item.projectName { detail("Project", project) }
                detail("Matched by", item.matchExplanation)
                detail("Modified", item.modified.formatted(date: .abbreviated, time: .standard))
                detail("Allocated", "\(ByteFormatter.formatFileSize(item.bytes)) (\(item.bytes.formatted()) bytes)")
            }
            if !item.linkedBytes.isEmpty {
                Text("Hard links share storage. Removing one name may free no space.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if let reason {
                Label(reason, systemImage: "lock.fill").foregroundStyle(.secondary)
            } else if item.target == .mac {
                Label("Moves to Trash after review.", systemImage: "trash")
            } else {
                Label("Permanently deleted after review.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            HStack {
                Button("Copy path") { copyPath(item) }
                if let project = item.projectName {
                    Button("View project") {
                        inspecting = nil
                        workspace.inspect(.project(project))
                    }.disabled(workspace.busy)
                }
                Spacer()
                Button("Done") { inspecting = nil }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 420)
    }

    private func detail(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled).lineLimit(3).help(value)
        }
    }

    private func copyPath(_ item: AIItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.path, forType: .string)
    }
}
