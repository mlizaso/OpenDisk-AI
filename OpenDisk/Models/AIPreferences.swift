import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class AIPreferences {
    private let defaults: UserDefaults?
    var plan: AIPlan { didSet { save(plan, "plan") } }
    private(set) var presets: [String: AIPlan] { didSet { save(presets, "presets") } }
    var sort: AIResultSort { didSet { save(sort, "sort") } }
    var roots: [String] {
        didSet {
            save(roots, "roots")
            pausedRoots.formIntersection(roots)
        }
    }
    private(set) var folderWarning: String?
    private(set) var pausedRoots: Set<String> {
        didSet {
            folderWarning = nil
            save(pausedRoots, "pausedRoots")
        }
    }
    var scanRoots: [String] { roots.filter { !pausedRoots.contains($0) } }
    private(set) var keepIndex: AIKeepRules.Index
    private(set) var keep: AIKeepRules {
        didSet {
            keepIndex = AIKeepRules.Index(keep)
            if !keep.isUnreadable { save(keep, "keep") }
        }
    }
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
    var scanOnLaunch: Bool { didSet { save(scanOnLaunch, "scanOnLaunch") } }
    private(set) var dockerWarning: String?
    var includeDocker: Bool {
        didSet {
            if includeDocker && dockerWarning != nil {
                resumeAllContainers()
                dockerWarning = nil
            }
            save(includeDocker, "includeDocker")
        }
    }
    private(set) var pausedContainers: Set<String> { didSet { save(pausedContainers, "pausedContainers") } }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        // Missing preferences use first-launch defaults. An unreadable setting
        // must not silently expand the scope of a launch or hourly scan.
        func saved<Value: Decodable>(_ key: String, _ initial: Value) -> Value? {
            guard let defaults, defaults.object(forKey: "ai." + key) != nil else { return initial }
            guard let data = defaults.data(forKey: "ai." + key) else { return nil }
            return try? JSONDecoder().decode(Value.self, from: data)
        }
        func read<Value: Decodable>(_ key: String, _ fallback: Value) -> Value {
            saved(key, fallback) ?? fallback
        }
        plan = read("plan", AIPlan())
        presets = read("presets", [:])
        sort = read("sort", AIResultSort.largest)
        let savedRoots = read("roots", [String]())
        roots = savedRoots
        let paused = saved("pausedRoots", Set<String>())
        pausedRoots = paused?.intersection(savedRoots) ?? Set(savedRoots)
        if paused == nil && !savedRoots.isEmpty {
            folderWarning = "Saved folder choices couldn’t be read. All added folders are paused. Check the ones to include in Scan coverage."
        }
        let decoded = saved("keep", AIKeepRules()) ?? .unreadable
        let rules = decoded.valid ? decoded : AIKeepRules.unreadable
        keep = rules
        keepIndex = AIKeepRules.Index(rules)
        let enabled = read("trackHistory", true)
        var savedHistory = enabled ? read("history", AIHistory()) : AIHistory()
        savedHistory.prune()
        history = savedHistory
        trackHistory = enabled
        notify = enabled && read("notify", false)
        thresholdMB = read("threshold", 1000)
        hourly = read("hourly", false)
        menuBar = read("menuBar", false)
        scanOnLaunch = saved("scanOnLaunch", true) ?? false
        let skips = saved("pausedContainers", Set<String>())
        let validSkips = skips?.allSatisfy { Data(base64Encoded: $0)?.count == SHA256.Digest.byteCount } == true
        pausedContainers = validSkips ? (skips ?? []) : []
        includeDocker = validSkips && saved("includeDocker", true) == true
        if !validSkips {
            dockerWarning = "Saved container skips couldn’t be read. Turning Docker on clears the list and includes all running containers."
        }
        if defaults?.data(forKey: "ai.history") != nil { save(savedHistory, "history") }
    }

    func setKeep(_ rules: AIKeepRules) { keep = rules }

    func includeRoot(_ path: String, enabled: Bool) {
        guard roots.contains(path) else { return }
        if enabled { pausedRoots.remove(path) }
        else { pausedRoots.insert(path) }
    }

    // Remember the full container identity across renames, without saving a
    // name, image or raw Docker identifier. Replacements with a reused name
    // are distinct containers.
    private func key(_ target: AITarget) -> String {
        Data(SHA256.hash(data: Data(target.id.utf8))).base64EncodedString()
    }

    func isPaused(_ target: AITarget) -> Bool {
        !pausedContainers.isEmpty && target != .mac && pausedContainers.contains(key(target))
    }

    func pause(_ target: AITarget) {
        guard target != .mac else { return }
        pausedContainers.insert(key(target))
    }

    func resume(_ target: AITarget) { pausedContainers.remove(key(target)) }

    func resumeAllContainers() { pausedContainers.removeAll() }

    func presetName(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return presets.keys.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name
    }

    func savePreset(_ input: String) {
        guard let name = presetName(input) else { return }
        presets[name] = plan
    }

    func removePreset(_ name: String) { presets[name] = nil }

    private func save<Value: Encodable>(_ value: Value, _ key: String) {
        guard let defaults, let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: "ai." + key)
    }
}
