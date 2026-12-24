import SwiftUI

struct AIDuplicateView: View {
    let workspace: AIWorkspace
    @State private var hints: [AIDuplicates.Group]?
    @State private var verified: AIDuplicates.Result?
    @State private var checking = false
    @State private var includeSessions = true
    @State private var query = ""

    var body: some View {
        Text(verified == nil
             ? "Suggestions match category, name and allocated size. Verify Mac files before selecting duplicates."
             : "Keep at least one copy. Choose individual files or select all except the most recently modified copy.")
            .foregroundStyle(.secondary)
        HStack {
            if checking {
                VerificationProgress(workspace: workspace, includeSessions: includeSessions) { result in
                    guard checking else { return }
                    if let result, workspace.registerVerified(result) { verified = result }
                    checking = false
                }
                Spacer()
                Button("Stop") { checking = false }
            } else if let verified {
                Text("\(verified.checked) files compared · \(verified.skipped) skipped · \(verified.groups.count) matching groups")
                    .font(.caption)
                Spacer()
                Button("Back to suggestions") { self.verified = nil }
            } else {
                Toggle("Include session history", isOn: $includeSessions)
                    .toggleStyle(.checkbox)
                    .help("When off, conversation files are excluded from content verification.")
                Spacer()
                Button("Verify Mac files") {
                    checking = true
                }.disabled(workspace.preferences.keep.isUnreadable)
            }
        }
        if let groups = verified?.groups ?? hints {
            let filtered = matchingGroups(groups)
            if groups.isEmpty {
                ContentUnavailableView(verified == nil ? "No matching names and sizes" : "No matching file contents",
                                       systemImage: "square.on.square")
            } else {
                TextField("Find groups by path, tool or container", text: $query)
                List(filtered) { group in
                    let newest = verified == nil ? nil : group.newest
                    Section {
                        ForEach(group.items) { item in
                            HStack {
                                if verified != nil {
                                    if let reason = workspace.protection(item) {
                                        Image(systemName: "lock.fill").help(reason).accessibilityLabel(reason)
                                    } else {
                                        Toggle("Select \(item.path)", isOn: Binding(
                                            get: { workspace.selection[item.id] != nil },
                                            set: { workspace.select([item], enabled: $0) }
                                        )).labelsHidden().toggleStyle(.checkbox)
                                            .accessibilityIdentifier("select-verified-duplicate")
                                    }
                                }
                                VStack(alignment: .leading) {
                                    HStack {
                                        Text(verbatim: item.target.name).fontWeight(.medium)
                                        Text(item.modified, format: .dateTime.month().day().year().hour().minute())
                                            .font(.caption).foregroundStyle(.secondary)
                                        if newest?.id == item.id {
                                            Text("Newest").font(.caption).foregroundStyle(.indigo)
                                        }
                                    }
                                    Text(verbatim: item.path).font(.caption).textSelection(.enabled)
                                }
                                Spacer()
                                Text(ByteFormatter.formatFileSize(item.bytes)).monospacedDigit()
                            }
                        }
                    } header: {
                        HStack {
                            Text(verified == nil ? "Possible duplicates" : "Same file contents")
                            Text("· \(group.items.count) items")
                            Spacer()
                            if let newest {
                                Button("Select all but newest") { workspace.selectOlderCopies(in: group) }
                                    .buttonStyle(.link)
                                    .help("Keep \(newest.path). Ties use a stable path order.")
                            }
                        }
                    }
                }
                .overlay {
                    if filtered.isEmpty { ContentUnavailableView.search(text: query) }
                }
            }
        } else { ProgressView() }
        Text(verified == nil
             ? "Verification reads eligible Mac files of matching length across the inventory, including groups outside this search. Folders and containers are suggestions only. No content or hashes are saved."
             : "Checked files go to Review selection. Cleanup skips a file if no unchanged copy would remain.")
            .font(.caption).foregroundStyle(.secondary)
            .task(id: workspace.revision) {
                verified = nil
                checking = false
                let items = workspace.allItems
                let result = await Task.detached { AIDuplicates.candidates(items) }.value
                if !Task.isCancelled { hints = result }
            }
    }

    private func matchingGroups(_ groups: [AIDuplicates.Group]) -> [AIDuplicates.Group] {
        var search = AIItemSearch(query)
        guard !search.term.isEmpty else { return groups }
        // Keep every copy visible when even one path matches.
        return groups.filter { group in group.items.contains { search.matches($0) } }
    }
}

// Keep frequent progress updates local so they don't refilter every suggestion.
private struct VerificationProgress: View {
    let workspace: AIWorkspace
    let includeSessions: Bool
    let finish: @MainActor (AIDuplicates.Result?) -> Void
    @State private var progress: AIDuplicates.Progress?

    var body: some View {
        VStack(alignment: .leading) {
            switch progress {
            case .inspecting(let current, let total):
                ProgressView(value: Double(current), total: Double(total)) {
                    Text("Checking Mac files · \(current) of \(total)")
                }
            case .comparing(let current, let total):
                ProgressView(value: Double(current), total: Double(total)) {
                    Text("Comparing locally · \(current) of \(total)")
                }
            case .rechecking: ProgressView("Rechecking matches…").controlSize(.small)
            case nil: ProgressView("Preparing comparison…").controlSize(.small)
            }
        }
        .task {
            let items = workspace.reports[.mac]?.items ?? []
            let result = try? await AIDuplicates.verify(items, keep: workspace.preferences.keep,
                                                        includeSessions: includeSessions) { update in
                if !Task.isCancelled { progress = update }
            }
            if !Task.isCancelled { finish(result) }
        }
    }
}
