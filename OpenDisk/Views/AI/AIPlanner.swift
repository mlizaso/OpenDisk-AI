import SwiftUI

struct AIPlanner: View {
    @Bindable var preferences: AIPreferences
    let tools: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var confirmingRemoval = false

    private var selectedPreset: String? {
        guard let saved = preferences.presetName(name), preferences.presets[saved] != nil else { return nil }
        return saved
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Cleanup filters").font(.headline)
                Spacer()
                if !preferences.presets.isEmpty {
                    Menu("Saved filters") {
                        ForEach(preferences.presets.keys.sorted(), id: \.self) { key in
                            Button {
                                guard let plan = preferences.presets[key] else { return }
                                preferences.plan = plan
                                name = key
                            } label: { Text(verbatim: key) }
                        }
                    }.fixedSize()
                }
                Button("Reset") {
                    name = ""
                    preferences.plan = AIPlan()
                }.buttonStyle(.link)
            }
            Picker("Profile", selection: $preferences.plan.profile) {
                ForEach(AIPlan.Profile.allCases, id: \.self) { profile in Text(profile.rawValue).tag(profile) }
            }
            switch preferences.plan.profile {
            case .all: Text("Show all categories and ages.")
            case .conservative: Text("Logs and caches untouched for at least 30 days.")
            case .balanced: Text("Logs and caches older than 7 days, plus scratch and sessions older than 30 days.")
            case .inactive: Text("Scratch, worktrees and sessions untouched for 30 days. Age alone cannot confirm abandonment.")
            case .recent:
                Picker("Modified in the last", selection: $preferences.plan.recentPeriod) {
                    ForEach(AIPlan.RecentPeriod.allCases, id: \.self) { period in
                        Text(period.label).tag(period)
                    }
                }
                Text("Uses the latest modification time in each result. Rescan to find new files.")
                    .font(.caption).foregroundStyle(.secondary)
            case .custom:
                HStack {
                    Text("Minimum age")
                    Spacer()
                    TextField("Days", value: $preferences.plan.days, format: .number)
                        .frame(width: 64)
                    Text("days")
                }
                HStack {
                    Text("Minimum size")
                    Spacer()
                    TextField("MB", value: $preferences.plan.megabytes, format: .number)
                        .frame(width: 64)
                    Text("MB")
                }
                Picker("Tool", selection: $preferences.plan.tool) {
                    Text("All tools").tag(String?.none)
                    if let tool = preferences.plan.tool, !tools.contains(tool) {
                        Text("\(tool) (absent)").tag(Optional(tool))
                    }
                    ForEach(tools, id: \.self) { tool in Text(tool).tag(Optional(tool)) }
                }
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)]) {
                    ForEach(AIKind.allCases, id: \.self) { kind in
                        Toggle(kind.title, isOn: Binding(
                            get: { preferences.plan.categories.contains(kind) },
                            set: { value in
                                if value { preferences.plan.categories.insert(kind) }
                                else { preferences.plan.categories.remove(kind) }
                            }
                        ))
                    }
                }
            }
            Divider()
            Picker("Cleanup status", selection: $preferences.plan.status) {
                ForEach(AIPlan.Status.allCases, id: \.self) { status in
                    Text(status.rawValue).tag(status)
                }
            }
            if preferences.plan.status == .protected {
                Text("Includes read-only, recently modified and kept items, and the last verified copy.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField("Save filter as…", text: $name)
                Button(selectedPreset == nil ? "Save" : "Update") { preferences.savePreset(name) }
                    .disabled(preferences.presetName(name) == nil ||
                              selectedPreset.flatMap { preferences.presets[$0] } == preferences.plan)
                if let key = selectedPreset {
                    Button("Delete saved filter", systemImage: "trash") { confirmingRemoval = true }
                        .labelStyle(.iconOnly)
                        .help("Delete saved filter “\(key)”")
                        .confirmationDialog("Delete saved filter “\(key)”?", isPresented: $confirmingRemoval) {
                            Button("Delete saved filter", role: .destructive) {
                                preferences.removePreset(key)
                                name = ""
                            }
                            Button("Cancel", role: .cancel) {}
                        }
                }
            }
            Text("OpenDisk remembers the current filters. Save a named copy to reuse it. Filters never select or remove items.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .onChange(of: preferences.plan) {
            preferences.plan.days = max(0, preferences.plan.days)
            preferences.plan.megabytes = max(0, preferences.plan.megabytes)
        }
        .padding(18).frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }
}

enum AIPanel: String, Identifiable, CaseIterable {
    case projects = "Projects"
    case history = "What grew?"
    case models = "Model manager"
    case duplicates = "Duplicates"
    case coverage = "Scan coverage"
    case rules = "Always keep"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .projects: "folder"
        case .history: "chart.line.uptrend.xyaxis"
        case .models: "cpu"
        case .duplicates: "square.on.square"
        case .coverage: "list.bullet.clipboard"
        case .rules: "lock.shield"
        }
    }
}
