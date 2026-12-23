import SwiftUI

struct AIReviewSheet: View {
    let original: [AIItem]
    let confirm: ([AIItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var excluded: Set<String> = []

    var body: some View {
        let items = original.filter { !excluded.contains($0.id) }
        let local = items.filter { $0.target == .mac }
        let docker = items.filter { $0.target != .mac }
        let action = docker.isEmpty ? "Move to Trash" : local.isEmpty ? "Delete permanently" : "Move to Trash and delete"
        let kinds = Set(items.map(\.kind))
        VStack(alignment: .leading, spacing: 14) {
            Text("Review selection").font(.title2.bold())
            Text("\(items.count) selected · \(ByteFormatter.formatFileSize(items.totalBytes))")
            if !local.isEmpty {
                Label("Mac Trash · \(local.count) selected · \(ByteFormatter.formatFileSize(local.totalBytes)). Empty the Trash later to reclaim space.",
                      systemImage: "trash")
            }
            if !docker.isEmpty {
                Label("Docker · \(docker.count) selected · \(ByteFormatter.formatFileSize(docker.totalBytes)). Permanent deletion cannot be undone.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Button("Keep all Docker items") {
                    excluded.formUnion(original.filter { $0.target != .mac }.map(\.id))
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(original) { item in
                        HStack {
                            Toggle("Include \(item.path)", isOn: Binding(
                                get: { !excluded.contains(item.id) },
                                set: { include in
                                    if include { excluded.remove(item.id) } else { excluded.insert(item.id) }
                                }
                            )).labelsHidden().toggleStyle(.checkbox)
                                .accessibilityIdentifier("include-reviewed-item")
                            AIReceiptRow(item: item, status: nil)
                                .opacity(excluded.contains(item.id) ? 0.5 : 1)
                        }.padding(.leading, 10)
                    }
                }
            }
            .frame(minHeight: 170, maxHeight: 320)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            ForEach(AIKind.allCases.filter { kinds.contains($0) }, id: \.self) { kind in
                Label(kind.detail, systemImage: kind.symbol).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, role: .destructive) { confirming = true }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(items.isEmpty)
            }
            .confirmationDialog("Remove all \(items.count) selected items?", isPresented: $confirming, titleVisibility: .visible) {
                Button(action, role: .destructive) {
                    dismiss()
                    confirm(items)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(!docker.isEmpty ? "Deletion inside Docker is permanent. Close any affected tools first." :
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
