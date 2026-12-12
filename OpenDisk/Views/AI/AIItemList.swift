import SwiftUI

struct AIItemList: View {
    let workspace: AIWorkspace
    let items: [AIItem]
    @Binding var filter: AIKind?
    @State private var expanded = Set<AIGroup.ID>()
    @State private var search = ""

    var body: some View {
        let groups = AIGroup.make(from: items, query: search, kind: filter)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Scan results").font(.system(size: 17, weight: .semibold))
                if let filter {
                    Button {
                        self.filter = nil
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
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search items", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: 200, height: 29)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.07)))
            }
            .padding(.bottom, 14)
            if groups.isEmpty {
                ContentUnavailableView.search(text: search.isEmpty ? filter?.title ?? "" : search)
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
        .onChange(of: workspace.scope) { search = ""; expanded.removeAll() }
    }

    private func groupRow(_ group: AIGroup) -> some View {
        let key = group.id
        let available = group.items.filter { $0.blockedReason == nil }
        let selected = available.filter { workspace.selection[$0.id] != nil }.count
        let open = expanded.contains(key)
        return HStack(spacing: 10) {
            if available.isEmpty {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary).frame(width: 16)
                    .help("All items in this group are protected. Expand to see why.")
            } else {
                Toggle("Select eligible \(key.tool) \(key.kind.title)", isOn: Binding(
                    get: { selected == available.count },
                    set: { workspace.select(available, enabled: $0) }
                ))
                .toggleStyle(.checkbox).labelsHidden()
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
        HStack(spacing: 10) {
            if let reason = item.blockedReason {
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
                if let reason = item.blockedReason {
                    Text(reason).font(.caption).foregroundStyle(.orange)
                }
            }
            .lineLimit(1).truncationMode(.middle)
            .help(item.path)
            Spacer(minLength: 0)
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
            Button("Copy path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        }
    }
}
