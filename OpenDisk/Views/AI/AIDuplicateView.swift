import SwiftUI

struct AIDuplicateView: View {
    let workspace: AIWorkspace
    @State private var hints: [AIDuplicates.Group]?
    @State private var verified: AIDuplicates.Result?
    @State private var checking = false

    var body: some View {
        Text(verified == nil
             ? "Suggestions match category, name and allocated size. Verify Mac files before selecting duplicates."
             : "Keep at least one copy. Uncheck another file to change which copy stays.")
            .foregroundStyle(.secondary)
        HStack {
            if checking {
                ProgressView().controlSize(.small)
                Text("Comparing files locally…")
                Button("Stop") { checking = false }
            } else if let verified {
                Text("\(verified.checked) files compared · \(verified.skipped) protected, linked, changed or unsupported")
                    .font(.caption)
                Spacer()
                Button("Back to suggestions") { self.verified = nil }
            } else {
                Text("Verification reads eligible Mac files of matching length, including sessions. No content or hashes are saved.")
                    .font(.caption)
                Spacer()
                Button("Verify Mac files") { checking = true }
            }
        }
        if let groups = verified?.groups ?? hints {
            if groups.isEmpty {
                ContentUnavailableView(verified == nil ? "No matching names and sizes" : "No matching file contents",
                                       systemImage: "square.on.square")
            } else {
                List(groups) { group in
                    Section(verified == nil ? "Possible duplicates" : "Same file contents") {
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
                                    Text(item.target.name).fontWeight(.medium)
                                    Text(verbatim: item.path).font(.caption).textSelection(.enabled)
                                }
                                Spacer()
                                Text(ByteFormatter.formatFileSize(item.bytes)).monospacedDigit()
                            }
                        }
                    }
                }
            }
        } else { ProgressView() }
        Text(verified == nil
             ? "Folders and containers are suggestions only. Names and sizes can match even when the contents differ."
             : "Checked files go to Review selection. Cleanup skips a file if no unchanged copy would remain.")
            .font(.caption).foregroundStyle(.secondary)
            .task(id: workspace.revision) {
                verified = nil
                checking = false
                let items = workspace.allItems
                let result = await Task.detached { AIDuplicates.candidates(items) }.value
                if !Task.isCancelled { hints = result }
            }
            .task(id: checking) {
                guard checking else { return }
                let result = try? await AIDuplicates.verify(workspace.allItems, keep: workspace.preferences.keep)
                guard !Task.isCancelled else { return }
                if let result, workspace.registerVerified(result) { verified = result }
                checking = false
            }
    }
}
