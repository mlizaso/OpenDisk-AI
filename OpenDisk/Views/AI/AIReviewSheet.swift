import SwiftUI

struct AIReviewSheet: View {
    let confirm: ([AIItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var review: AIReview
    @State private var query = ""

    init(original: [AIItem], confirm: @escaping ([AIItem]) -> Void) {
        _review = State(initialValue: AIReview(original: original))
        self.confirm = confirm
    }

    var body: some View {
        let matches = review.matches(query)
        let items = review.selected
        let totals = review.totals
        let action = totals.dockerCount == 0 ? "Move to Trash" :
            totals.localCount == 0 ? "Delete permanently" : "Move to Trash and delete"
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Review selection").font(.title2.bold())
                Spacer()
                Menu("Exclude category") {
                    ForEach(review.kinds, id: \.self) { kind in
                        Button("\(kind.title) (\(review.counts[kind, default: 0]))") { review.exclude(kind) }
                    }
                }
                .fixedSize().disabled(items.isEmpty)
                .help("Exclude every selected item in this category, including those outside your search")
            }
            HStack {
                Text("\(items.count) selected · \(ByteFormatter.formatFileSize(totals.bytes))")
                Spacer()
                if matches.hiddenSelected > 0 {
                    Text("\(matches.hiddenSelected) selected outside search").foregroundStyle(.orange)
                }
            }
            if totals.localCount > 0 {
                Label("Mac Trash · \(totals.localCount) selected · \(ByteFormatter.formatFileSize(totals.localBytes)). Empty the Trash later to reclaim space.",
                      systemImage: "trash")
            }
            if totals.dockerCount > 0 {
                Label("Docker · \(totals.dockerCount) selected · \(ByteFormatter.formatFileSize(totals.dockerBytes)). Permanent deletion cannot be undone.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Button("Exclude Docker from this cleanup") {
                    review.include(false, ids: Set(items.filter { $0.target != .mac }.map(\.id)))
                }
            }
            HStack {
                TextField("Find a path, tool or container", text: $query)
                if !query.isEmpty {
                    Button("Clear search") { query = "" }.buttonStyle(.link)
                    Button("Exclude shown") { review.include(false, ids: matches.shownSelectedIDs) }
                        .disabled(matches.shownSelectedIDs.isEmpty)
                        .help("Remove the visible matches from this cleanup")
                    if matches.hiddenSelected > 0 {
                        Button("Exclude hidden") {
                            review.include(false, ids: Set(items.map(\.id)).subtracting(matches.shownSelectedIDs))
                        }.help("Remove all items outside the search from this cleanup")
                    }
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(matches.shown) { item in
                        HStack {
                            Toggle("Include \(item.path)", isOn: Binding(
                                get: { !review.excluded.contains(item.id) },
                                set: { review.include($0, ids: [item.id]) }
                            )).labelsHidden().toggleStyle(.checkbox)
                                .accessibilityIdentifier("include-reviewed-item")
                            AIReceiptRow(item: item, status: nil)
                                .opacity(review.excluded.contains(item.id) ? 0.5 : 1)
                        }.padding(.leading, 10)
                    }
                }
            }
            .frame(minHeight: 135, maxHeight: 255)
            .overlay {
                if matches.shown.isEmpty { Text("No matching items").foregroundStyle(.secondary) }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            ForEach(review.kinds, id: \.self) { kind in
                Label(kind.detail, systemImage: kind.symbol).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if matches.hiddenSelected > 0 {
                    Button("Show all before cleanup") { query = "" }.buttonStyle(.borderedProminent)
                } else {
                    Button(action, role: .destructive) { confirming = true }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .disabled(items.isEmpty)
                }
            }
            .confirmationDialog("Remove all \(items.count) selected items?", isPresented: $confirming, titleVisibility: .visible) {
                Button(action, role: .destructive) {
                    dismiss()
                    confirm(items)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(totals.dockerCount == 0 ? "Close affected tools first. Items will move to the Mac Trash." :
                    "\(totals.dockerCount) Docker items will be deleted permanently. Close affected tools first.")
            }
        }
        .padding(24).frame(width: 615)
    }

}

struct AIReceiptSheet: View {
    let workspace: AIWorkspace
    let receipts: [AIReceipt]
    private let summary: AIReceipt.Summary
    @Environment(\.dismiss) private var dismiss
    @State private var filter = Filter.all
    @State private var query = ""

    init(workspace: AIWorkspace) {
        self.workspace = workspace
        receipts = workspace.receipts
        summary = AIReceipt.Summary(workspace.receipts)
    }

    private enum Filter: String, CaseIterable {
        case all = "All", failed = "Needs attention", skipped = "Skipped", completed = "Completed"

        func includes(_ receipt: AIReceipt) -> Bool {
            switch self {
            case .all: true
            case .failed: receipt.failure != nil
            case .skipped: receipt.outcome == .skipped
            case .completed: receipt.outcome == .completed
            }
        }
    }

    var body: some View {
        let completed = summary.completed
        var search = AIItemSearch(query)
        let shown = receipts.filter { filter.includes($0) && search.matches($0.item) }
        let (remaining, listedAgain) = workspace.receiptMatches(shown)
        VStack(alignment: .leading, spacing: 16) {
            Text("Cleanup results").font(.title2.bold())
            Text("\(completed.count) completed · \(summary.failures) need attention · \(summary.skipped) skipped")
            VStack(alignment: .leading, spacing: 4) {
                if completed.localCount > 0 {
                    Label("\(ByteFormatter.formatFileSize(completed.localBytes)) moved to Mac Trash", systemImage: "trash")
                }
                if completed.dockerCount > 0 {
                    Label("\(ByteFormatter.formatFileSize(completed.dockerBytes)) deleted inside Docker", systemImage: "cube")
                }
                Text("Sizes reflect the scan before cleanup. Disk space may not be available immediately.")
                    .font(.caption).foregroundStyle(.secondary)
                if workspace.scanning {
                    ProgressView("Refreshing the inventory…").controlSize(.small)
                } else if !listedAgain.isEmpty {
                    HStack {
                        Label("Some completed paths are listed again. Their contents may have changed.",
                              systemImage: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("View \(listedAgain.count) in results") {
                            workspace.inspect(.listedAgain(listedAgain))
                            dismiss()
                        }.buttonStyle(.link)
                    }
                }
            }
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
            }.pickerStyle(.segmented).labelsHidden()
            TextField("Find a path, tool or container", text: $query)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown, id: \.item.id) { receipt in
                        AIReceiptRow(item: receipt.item, status: listedAgain.contains(receipt.item.id) ?
                                     receipt.status + " · Path listed again" : receipt.status)
                            .foregroundStyle(receipt.failure == nil ? Color.primary : .red)
                    }
                }
            }
            .overlay {
                if shown.isEmpty { Text("No matching results").foregroundStyle(.secondary) }
            }
            HStack {
                Text("\(shown.count) of \(receipts.count) items").foregroundStyle(.secondary)
                Spacer()
                if !remaining.isEmpty {
                    Button("View \(remaining.count) unfinished in results") {
                        workspace.inspect(.unfinished(remaining))
                        dismiss()
                    }
                    .help("View matching paths that still exist in the scan. Contents may have changed. Nothing is selected automatically.")
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 615, height: 540)
    }
}

private struct AIReceiptRow: View {
    let item: AIItem
    let status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: item.target.name).fontWeight(.semibold)
                if item.target != .mac { Text(String(item.target.id.prefix(12))).foregroundStyle(.secondary) }
                Spacer()
                Text(ByteFormatter.formatFileSize(item.bytes))
            }
            Text(verbatim: item.path.debugDescription)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let status { Text(verbatim: status).font(.caption).fontWeight(.medium).textSelection(.enabled) }
        }
        .padding(10)
        Divider()
    }
}
