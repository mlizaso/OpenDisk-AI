import SwiftUI

enum AIModelFilter: String, CaseIterable {
    case all = "All"
    case standalone = "Standalone"
    case split = "Split files"
    case downloads = "Partial downloads"
    case unlisted = "Unlisted blobs"
    case shared = "Shared storage"
    case limited = "Incomplete details"

    func includes(_ store: AIModelStore) -> Bool {
        switch self {
        case .all: true
        case .standalone: store.isStandalone
        case .split: AISplitModel.part(store.item) != nil
        case .downloads: store.incompleteFiles > 0
        case .unlisted: store.unlistedFiles > 0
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
    let splitModels: [AISplitModel]

    init(_ stores: [AIModelStore]) {
        self.stores = stores
        totalBytes = stores.map(\.item).totalBytes
        splitModels = AISplitModel.groups(in: stores)
    }

    static func load(_ items: [AIItem]) async -> Self {
        Self(await AIModelService.inspect(items))
    }

    func matchingSets(query: String) -> [AISplitModel] {
        var search = AIItemSearch(query)
        if search.term.isEmpty { return splitModels }
        return splitModels.filter { group in
            group.parts.contains { item in search.matches(item) { word in group.name.localizedCaseInsensitiveContains(word) } }
        }
    }

    func matches(_ filter: AIModelFilter, query: String) -> [AIModelStore] {
        var search = AIItemSearch(query)
        if filter == .all && search.term.isEmpty { return stores }
        return stores.filter { store in
            guard filter.includes(store) else { return false }
            return search.matches(store.item) { word in
                !store.isStandalone && (store.name.localizedCaseInsensitiveContains(word)
                    || store.versions.contains { $0.name.localizedCaseInsensitiveContains(word) })
            }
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
            let result = await AIModelInventory.load(items)
            if !Task.isCancelled { inventory = result }
        }
    }

    private func results(_ inventory: AIModelInventory) -> some View {
        let sets = filter == .split ? inventory.matchingSets(query: search) : []
        let matches = filter == .split ? [] : inventory.matches(filter, query: search)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(ByteFormatter.formatFileSize(inventory.totalBytes)).font(.title2.bold())
                if filter == .split {
                    Text("overall · \(sets.count) of \(inventory.splitModels.count) sets").foregroundStyle(.secondary)
                } else {
                    Text("allocated · \(matches.count) of \(inventory.stores.count) shown").foregroundStyle(.secondary)
                }
                Spacer()
                TextField("Search models and versions", text: $search)
                    .textFieldStyle(.roundedBorder).frame(width: 225)
                if !search.isEmpty { Button("Clear") { search = "" }.buttonStyle(.link) }
            }
            Picker("Show", selection: $filter) {
                ForEach(AIModelFilter.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
            }.pickerStyle(.menu).fixedSize()
            if filter == .split {
                Text("Standalone GGUF and safetensors parts grouped by filename and folder. Unseen numbers may be outside the scan. Contents are not verified.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if filter == .unlisted {
                Text("Only standard Mac Ollama stores with complete tag references are checked. Other tools or an active download may still need these files.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Read-only. The total counts shared files once across all stores. Potential savings include only files unique to a version. The original app may retain them.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !sets.isEmpty {
                List(sets) { group in splitRow(group) }.listStyle(.inset)
            } else if matches.isEmpty {
                ContentUnavailableView {
                    Label(filter == .split ? "No matching split models" : "No matching models", systemImage: "magnifyingglass")
                } description: {
                    if filter == .split {
                        Text("Try a deep scan or add a folder with files like model-00001-of-00003.safetensors.")
                    } else if filter == .unlisted {
                        Text("No unlisted blobs found in the verified stores matching your search.")
                    }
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

    private func splitRow(_ group: AISplitModel) -> some View {
        let first = group.parts[0]
        let folder = (first.path as NSString).deletingLastPathComponent
        return DisclosureGroup {
            LazyVStack(alignment: .leading) {
                ForEach(group.parts) { part in
                    HStack {
                        Text(verbatim: (part.path as NSString).lastPathComponent)
                            .textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(part.path)
                        Spacer()
                        Text(ByteFormatter.formatFileSize(part.bytes)).monospacedDigit()
                    }.font(.caption)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(verbatim: group.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(ByteFormatter.formatFileSize(group.bytes)).monospacedDigit()
                }
                Text(verbatim: "\(first.target.name) · \(folder)").textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary).help(folder)
                HStack {
                    Text("\(group.parts.count) of \(group.id.expected) parts seen")
                    if let missing = group.missing {
                        Text("Not seen · \(missing)").foregroundStyle(.orange).textSelection(.enabled)
                    }
                }.font(.caption)
            }.padding(.vertical, 5)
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
            if store.unlistedFiles > 0 {
                Label("\(store.unlistedFiles) blobs outside known tags · \(ByteFormatter.formatFileSize(store.unlistedBytes)) · May still be in use",
                      systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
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
