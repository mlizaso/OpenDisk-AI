import SwiftUI

enum AIModelFilter: String, CaseIterable {
    case all = "All"
    case standalone = "Standalone"
    case downloads = "Partial downloads"
    case shared = "Shared storage"
    case limited = "Incomplete details"

    func includes(_ store: AIModelStore) -> Bool {
        switch self {
        case .all: true
        case .standalone: store.isStandalone
        case .downloads: store.incompleteFiles > 0
        case .shared:
            store.sharedBytes > 0 || store.externalSharedBytes > 0 || !store.item.linkedBytes.isEmpty ||
                (store.item.tool == "Hugging Face" && store.item.path.hasSuffix("/blobs"))
        case .limited:
            store.warning != nil || store.versions.contains(where: { $0.missingFiles > 0 })
        }
    }
}

struct AIModelInventory: Sendable {
    let stores: [AIModelStore]
    let totalBytes: Int64

    init(_ stores: [AIModelStore]) {
        self.stores = stores
        totalBytes = stores.map(\.item).totalBytes
    }

    func matches(_ filter: AIModelFilter, query: String) -> [AIModelStore] {
        var search = AIItemSearch(query)
        if filter == .all && search.term.isEmpty { return stores }
        return stores.filter { store in
            guard filter.includes(store) else { return false }
            if search.matches(store.item) { return true }
            if store.isStandalone { return false }
            return store.name.localizedCaseInsensitiveContains(search.term)
                || store.versions.contains { $0.name.localizedCaseInsensitiveContains(search.term) }
        }
    }
}

struct AIModelManager: View {
    let items: [AIItem]
    @State private var inventory: AIModelInventory?
    @State private var search = ""
    @State private var filter = AIModelFilter.all

    var body: some View {
        Group {
            if let inventory {
                if inventory.stores.isEmpty {
                    ContentUnavailableView("No models found", systemImage: "cpu",
                        description: Text("Add a model folder in Scan coverage or use Deep scan to find GGUF and safetensors files."))
                } else {
                    results(inventory)
                }
            } else {
                ProgressView("Checking model files and manifests…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: items) {
            inventory = nil
            let result = await AIModelService.inspect(items)
            if !Task.isCancelled { inventory = AIModelInventory(result) }
        }
    }

    private func results(_ inventory: AIModelInventory) -> some View {
        let matches = inventory.matches(filter, query: search)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(ByteFormatter.formatFileSize(inventory.totalBytes)).font(.title2.bold())
                Text("allocated · \(matches.count) of \(inventory.stores.count) shown").foregroundStyle(.secondary)
                Spacer()
                TextField("Search models and versions", text: $search)
                    .textFieldStyle(.roundedBorder).frame(width: 225)
            }
            Picker("Show models", selection: $filter) {
                ForEach(AIModelFilter.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
            }.pickerStyle(.segmented).labelsHidden()
            Text("Read-only. The total counts shared files once across all stores. Potential savings include only files unique to a version. The original app may retain them.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if matches.isEmpty {
                ContentUnavailableView {
                    Label("No matching models", systemImage: "magnifyingglass")
                } actions: {
                    Button("Show all models") { filter = .all; search = "" }
                }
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
                if !item.linkedBytes.isEmpty {
                    Label("Hard links", systemImage: "link").foregroundStyle(.indigo)
                }
                Spacer()
                Text(item.modified, format: .dateTime.month().day().year())
            }.font(.caption).foregroundStyle(.secondary)
            Text(verbatim: item.path)
                .textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(item.path)
            if store.isStandalone {
                Text("Identified by filename only. Contents were not checked.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.externalSharedBytes > 0 {
                Label("Uses \(ByteFormatter.formatFileSize(store.externalSharedBytes)) counted in Shared blobs.",
                      systemImage: "link").font(.caption).foregroundStyle(.indigo)
            }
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
