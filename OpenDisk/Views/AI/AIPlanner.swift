import SwiftUI

struct AIPlanner: View {
    @Bindable var preferences: AIPreferences
    let tools: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Cleanup filters").font(.headline)
                Spacer()
                Button("Reset") { preferences.plan = AIPlan() }.buttonStyle(.link)
            }
            Picker("Profile", selection: $preferences.plan.profile) {
                ForEach(AIPlan.Profile.allCases, id: \.self) { profile in Text(profile.rawValue).tag(profile) }
            }
            switch preferences.plan.profile {
            case .all: Text("Show all categories and ages.")
            case .conservative: Text("Logs and caches untouched for at least 30 days.")
            case .balanced: Text("Logs and caches older than 7 days, plus scratch and sessions older than 30 days.")
            case .inactive: Text("Scratch, worktrees and sessions untouched for 30 days. Age alone cannot confirm abandonment.")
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
            Toggle("Only show eligible items", isOn: $preferences.plan.eligibleOnly)
            Text("Filters are saved automatically. They never select or remove items.")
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
