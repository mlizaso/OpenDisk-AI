import SwiftUI

struct AIDuplicateView: View {
    private struct Request: Identifiable {
        let id = UUID()
        let query: String
        let includeSessions: Bool
    }

    let workspace: AIWorkspace
    @State private var hints: [AIDuplicates.Group]?
    @State private var verified: AIDuplicates.Result?
    @State private var checking: Request?
    @State private var includeSessions = true
    @State private var query = ""
    @State private var resultsQuery = ""

    var body: some View {
        Text(verified == nil
             ? "Suggestions match category, name and allocated size. Verify Mac files before selecting duplicates."
             : "Keep at least one copy. Choose individual files or select all except the most recently modified copy.")
            .foregroundStyle(.secondary)
        HStack {
            if let request = checking {
                VerificationProgress(workspace: workspace, includeSessions: request.includeSessions, query: request.query) { result in
                    guard checking?.id == request.id else { return }
                    if let result, workspace.registerVerified(result) { verified = result }
                    checking = nil
                }
                .id(request.id)
                Spacer()
                Button("Stop") { checking = nil }
            } else if let verified {
                Text("\(verified.checked) compared · \(verified.uniqueLengths) unique sizes · \(verified.skipped) skipped · \(verified.groups.count) groups")
                    .font(.caption)
                Spacer()
                Button("Back to suggestions") { self.verified = nil }
            } else {
                Toggle("Include session history", isOn: $includeSessions)
                    .toggleStyle(.checkbox)
                    .help("When off, conversation files are excluded from content verification.")
                Spacer()
                Button(AIItemSearch(query).term.isEmpty ? "Verify Mac files" : "Verify matching Mac files") {
                    resultsQuery = ""
                    checking = Request(query: query, includeSessions: includeSessions)
                }.disabled(workspace.busy || workspace.preferences.keep.isUnreadable)
            }
        }
        if let verified, !verified.query.isEmpty {
            Text(verbatim: "Verified within “\(verified.query)”")
                .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                .help(verified.query)
        }
        HStack {
            TextField(verified == nil ? "Limit verification by path, project or tool" : "Filter verified groups",
                      text: verified == nil ? $query : $resultsQuery)
            if !(verified == nil ? query : resultsQuery).isEmpty {
                Button("Clear") {
                    if verified == nil { query = "" } else { resultsQuery = "" }
                }.buttonStyle(.link)
            }
        }.disabled(checking != nil)
        if let groups = verified?.groups ?? hints {
            let term = verified == nil ? query : resultsQuery
            let filtered = matchingGroups(groups, query: term)
            if groups.isEmpty {
                ContentUnavailableView(verified == nil ? "No matching names and sizes" : "No matching file contents",
                                       systemImage: "square.on.square",
                                       description: Text(verified == nil ? "Verification can still find copies with different names." :
                                                        "Try a wider search or check the session history setting."))
            } else {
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
                    if filtered.isEmpty { ContentUnavailableView.search(text: term) }
                }
            }
        } else { ProgressView() }
        Text(verified == nil
             ? "Suggestions show whole groups. Verification reads only eligible Mac files matching your search that have the same length as another match. No content or hashes are saved."
             : "Checked files go to Review selection. Cleanup skips a file if no unchanged copy would remain.")
            .font(.caption).foregroundStyle(.secondary)
            .task(id: workspace.revision) {
                verified = nil
                checking = nil
                let items = workspace.allItems
                let result = await Task.detached { AIDuplicates.candidates(items) }.value
                if !Task.isCancelled { hints = result }
            }
    }

    private func matchingGroups(_ groups: [AIDuplicates.Group], query: String) -> [AIDuplicates.Group] {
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
    let query: String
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
                    Text("Comparing locally · file \(current + 1) of \(total)")
                }
            case .reading(let completed, let total, let bytes, let length):
                ProgressView(value: Double(completed) + Double(bytes) / Double(length), total: Double(total)) {
                    Text("File \(completed + 1) of \(total) · \(ByteFormatter.formatFileSize(bytes)) of \(ByteFormatter.formatFileSize(length))")
                        .monospacedDigit()
                }
            case .rechecking: ProgressView("Rechecking matches…").controlSize(.small)
            case nil: ProgressView("Preparing comparison…").controlSize(.small)
            }
        }
        .task {
            let items = workspace.reports[.mac]?.items ?? []
            let result = try? await AIDuplicates.verify(items, keep: workspace.preferences.keep,
                                                        includeSessions: includeSessions, query: query) { update in
                if !Task.isCancelled { progress = update }
            }
            if !Task.isCancelled { finish(result) }
        }
    }
}
