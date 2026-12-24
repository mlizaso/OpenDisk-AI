import Foundation
import Observation

@MainActor
@Observable
final class AIPreferences {
    private let defaults: UserDefaults?
    var plan: AIPlan { didSet { save(plan, "plan") } }
    var roots: [String] { didSet { save(roots, "roots") } }
    private(set) var keep: AIKeepRules { didSet { save(keep, "keep") } }
    var history: AIHistory { didSet { save(history, "history") } }
    var trackHistory: Bool {
        didSet {
            save(trackHistory, "trackHistory")
            if !trackHistory { history = AIHistory(); notify = false }
        }
    }
    var notify: Bool { didSet { save(notify, "notify") } }
    var thresholdMB: Int { didSet { save(thresholdMB, "threshold") } }
    var hourly: Bool { didSet { save(hourly, "hourly") } }
    var menuBar: Bool { didSet { save(menuBar, "menuBar") } }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        func read<Value: Decodable>(_ key: String, _ fallback: Value) -> Value {
            guard let data = defaults?.data(forKey: "ai." + key),
                  let value = try? JSONDecoder().decode(Value.self, from: data) else { return fallback }
            return value
        }
        plan = read("plan", AIPlan())
        roots = read("roots", [])
        keep = read("keep", AIKeepRules())
        let enabled = read("trackHistory", true)
        var savedHistory = enabled ? read("history", AIHistory()) : AIHistory()
        savedHistory.prune()
        history = savedHistory
        trackHistory = enabled
        notify = enabled && read("notify", false)
        thresholdMB = read("threshold", 1000)
        hourly = read("hourly", false)
        menuBar = read("menuBar", false)
        if defaults?.data(forKey: "ai.history") != nil { save(savedHistory, "history") }
    }

    func setKeep(_ rules: AIKeepRules) { keep = rules }

    private func save<Value: Encodable>(_ value: Value, _ key: String) {
        guard let defaults, let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: "ai." + key)
    }
}
