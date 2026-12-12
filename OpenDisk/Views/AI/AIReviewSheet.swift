import SwiftUI

struct AIReviewSheet: View {
    let items: [AIItem]
    let confirm: ([AIItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    private var localCount: Int { items.filter { $0.target == .mac }.count }
    private var dockerCount: Int { items.count - localCount }
    private var action: String {
        if dockerCount == 0 { return "Move to Trash" }
        if localCount == 0 { return "Delete permanently" }
        return "Move to Trash and delete"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review selection").font(.title2.bold())
            Text("\(items.count) selected · \(ByteFormatter.formatFileSize(items.totalBytes))")
            if localCount > 0 {
                Label("Mac items (\(localCount)) will move to the Trash. Empty it later to reclaim space.",
                      systemImage: "trash")
            }
            if dockerCount > 0 {
                Label("Container items (\(dockerCount)) will be permanently deleted. This cannot be undone.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        AIReceiptRow(item: item, status: nil)
                    }
                }
            }
            .frame(minHeight: 170, maxHeight: 320)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            ForEach(AIKind.allCases.filter { kind in items.contains { $0.kind == kind } }, id: \.self) { kind in
                Label(kind.detail, systemImage: kind.symbol).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, role: .destructive) { confirming = true }
                    .buttonStyle(.borderedProminent).tint(.red)
            }
            .confirmationDialog("Remove all \(items.count) selected items?", isPresented: $confirming, titleVisibility: .visible) {
                Button(action, role: .destructive) {
                    dismiss()
                    confirm(items)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(dockerCount > 0 ? "Deletion inside Docker is permanent. Close any affected tools first." :
                        "Close any affected tools first. Items will move to the Mac Trash.")
            }
        }
        .padding(24).frame(width: 615)
    }
}

struct AIReceiptSheet: View {
    let receipts: [AIReceipt]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let failures = receipts.filter { $0.failure != nil }.count
        VStack(alignment: .leading, spacing: 16) {
            Text("Cleanup results").font(.title2.bold())
            Text("\(receipts.count - failures) completed · \(failures) need attention")
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(receipts, id: \.item.id) { receipt in
                        AIReceiptRow(item: receipt.item, status: receipt.failure ??
                                     (receipt.item.target == .mac ? "Moved to Trash" : "Deleted permanently"))
                            .foregroundStyle(receipt.failure == nil ? Color.primary : .red)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 615, height: 460)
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
            if let status { Text(status).font(.caption).fontWeight(.medium) }
        }
        .padding(10)
        Divider()
    }
}
