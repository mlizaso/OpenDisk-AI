import SwiftUI

struct AIModelManager: View {
    let items: [AIItem]
    @State private var stores: [AIModelStore]?
    @State private var search = ""

    var body: some View {
        Group {
            if let stores {
                if stores.isEmpty {
                    ContentUnavailableView("No models found", systemImage: "cpu",
                        description: Text("Scan a location that contains a supported model store."))
                } else {
                    inventory(stores)
                }
            } else {
                ProgressView("Checking model files and manifests…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: items) {
            stores = nil
            let result = await AIModelService.inspect(items)
            if !Task.isCancelled { stores = result }
        }
    }

    private func inventory(_ stores: [AIModelStore]) -> some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = stores.filter { store in
            query.isEmpty || [store.name, store.item.tool, store.item.path, store.item.target.name].contains {
                $0.localizedCaseInsensitiveContains(query)
            } || store.versions.contains { $0.name.localizedCaseInsensitiveContains(query) }
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(ByteFormatter.formatFileSize(stores.map(\.item).totalBytes)).font(.title2.bold())
                Text("allocated").foregroundStyle(.secondary)
                Spacer()
                TextField("Search models and versions", text: $search)
                    .textFieldStyle(.roundedBorder).frame(width: 225)
            }
            Text("Read-only. Each store counts shared files once. Potential savings include only files unique to a version. The original app may retain them.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if matches.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches) { store in
                            storeRow(store)
                            Divider()
                        }
                    }
                }
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func storeRow(_ store: AIModelStore) -> some View {
        let item = store.item
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: store.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if item.target == .mac {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.plain).help("Reveal in Finder").accessibilityLabel("Reveal in Finder")
                }
                Text(ByteFormatter.formatFileSize(item.bytes)).fontWeight(.semibold)
            }
            HStack {
                Text(verbatim: "\(item.tool) · \(item.target.name)")
                if store.sharedBytes > 0 {
                    Text("· \(ByteFormatter.formatFileSize(store.sharedBytes)) shared").foregroundStyle(.indigo)
                }
                Spacer()
                Text(item.modified, format: .dateTime.month().day().year())
            }.font(.caption).foregroundStyle(.secondary)
            Text(verbatim: item.path)
                .textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(item.path)
            if store.incompleteFiles > 0 {
                Label("Partial files · \(store.incompleteFiles) · \(ByteFormatter.formatFileSize(store.incompleteBytes))",
                      systemImage: "arrow.down.circle").font(.caption).foregroundStyle(.orange)
            }
            if let warning = store.warning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if !store.versions.isEmpty {
                DisclosureGroup("Versions and files (\(store.versions.count))") {
                    LazyVStack(spacing: 6) {
                        ForEach(store.versions, id: \.name) { version in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(verbatim: version.name).lineLimit(1).truncationMode(.middle).help(version.name)
                                    Spacer()
                                    if version.missingFiles > 0 {
                                        Text("\(version.missingFiles) missing or invalid").foregroundStyle(.orange)
                                    }
                                    Text(ByteFormatter.formatFileSize(version.bytes)).frame(minWidth: 65, alignment: .trailing)
                                }
                                HStack {
                                    if let bytes = version.exclusiveBytes {
                                        Text("Potential savings · \(ByteFormatter.formatFileSize(bytes))")
                                    } else {
                                        Text("Savings unknown · incomplete references")
                                    }
                                    Spacer()
                                    if version.sharedBytes > 0 {
                                        Text("\(ByteFormatter.formatFileSize(version.sharedBytes)) shared")
                                    }
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.padding(.top, 4)
                }.font(.callout)
            }
        }
        .monospacedDigit().padding(12)
    }
}
