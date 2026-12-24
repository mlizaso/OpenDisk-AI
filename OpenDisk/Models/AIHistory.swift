import CryptoKit
import Foundation

enum AIScanMode: String, Encodable, Sendable {
    case quick, deep, folders

    var title: String {
        switch self {
        case .quick: "Regular scan"
        case .deep: "Deep scan"
        case .folders: "Added folders only"
        }
    }
}

struct AIHistory: Codable, Sendable {
    struct Sample: Codable, Sendable {
        let key: String
        let time: Date
        let tools: [String: Int64]
        var bytes: Int64 { tools.values.reduce(0) { min(Int64.max - $0, $1) + $0 } }
    }

    private static let maximumScopes = 256
    private static let retention: TimeInterval = 30 * 86_400
    private var series = [String: [Sample]]()
    var samples: [Sample] { series.values.flatMap { $0 } }
    // Session-only, cleared with history. Never persist paths or fingerprints.
    var pinned: AIPinnedScan?

    // Preserve the on-disk samples array and compact older hourly histories on load.
    private enum CodingKeys: CodingKey { case samples }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try container.decode([Sample].self, forKey: .samples)
        series = Dictionary(grouping: saved, by: \.key).mapValues {
            Self.checkpoints($0.sorted { $0.time < $1.time })
        }
        limitScopes()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(samples, forKey: .samples)
    }

    static func key(for target: AITarget, mode: AIScanMode, roots: [String], excluded: [String] = [],
                    overrides: [String] = []) -> String {
        let scope = [mode.rawValue] + (target == .mac ? roots.sorted() : [])
        // Change only when discovery coverage changes. New catalog matches
        // can predate the upgrade and must not trigger a growth notification.
        let input = (["inventory-v3", target.id] + scope).joined(separator: "\0")
        var bytes = Data(input.utf8)
        if target == .mac && !overrides.isEmpty {
            bytes.append(contentsOf: "\0overrides\0".utf8)
            bytes.append(contentsOf: overrides.sorted().joined(separator: "\0").utf8)
        }
        if !excluded.isEmpty {
            bytes.append(contentsOf: "\0excluded\0".utf8)
            // Linux paths may have canonically equivalent spellings with different bytes.
            let paths = Set(excluded.map { Data($0.utf8) })
            for path in paths.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                bytes.append(path)
                bytes.append(0)
            }
        }
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    static func complete(_ report: AIReport) -> Bool {
        report.warnings.isEmpty && !report.coverage.contains { [.denied, .limited, .unavailable].contains($0.state) }
    }

    @discardableResult
    mutating func record(_ report: AIReport, key: String, time: Date = .now) -> Int64? {
        prune(at: time)
        guard Self.complete(report) else { return nil }
        var readings = series[key] ?? []
        let previous = readings.last { $0.time < time }
        let sample = Sample(key: key, time: time,
                            tools: Dictionary(grouping: report.items, by: \.tool).mapValues(AIAllocation(report.items).total))
        readings.removeAll { $0.time >= time }
        readings.append(sample)
        series[key] = Self.checkpoints(readings)
        limitScopes()
        return previous.map { sample.bytes - $0.bytes }
    }

    private static func checkpoints(_ readings: [Sample]) -> [Sample] {
        // Keep the first reading of each UTC day, plus the exact last two scans.
        // The first day still has a baseline when the seven-day boundary arrives.
        var day: Double?
        var result: [Sample] = []
        for (index, reading) in readings.enumerated() {
            let bucket = floor(reading.time.timeIntervalSinceReferenceDate / 86_400)
            if day != bucket || index >= readings.count - 2 { result.append(reading) }
            day = bucket
        }
        return result
    }

    private mutating func limitScopes() {
        guard series.count > Self.maximumScopes else { return }
        let oldest = series.compactMapValues { $0.last?.time }.sorted { $0.value < $1.value }
        for entry in oldest.prefix(series.count - Self.maximumScopes) { series[entry.key] = nil }
    }

    mutating func prune(at now: Date = .now) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        for (key, readings) in series where (readings.first?.time ?? .distantPast) < cutoff {
            let kept = readings.drop { $0.time < cutoff }
            series[key] = kept.isEmpty ? nil : Array(kept)
        }
    }

    struct Comparison: Sendable {
        let current: Sample
        let previous: Sample?
        let readings: [Sample]

        var change: Int64? { previous.map { current.bytes - $0.bytes } }

        func nearest(to time: Date?) -> Sample {
            guard let time else { return current }
            return readings.min {
                abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time))
            } ?? current
        }
    }

    func comparison(key: String, days: Int) -> Comparison? {
        guard let readings = series[key], let current = readings.last else { return nil }
        let cutoff = current.time.addingTimeInterval(-Double(days) * 86_400)
        let previous = readings.last { $0.time < current.time && $0.time <= cutoff }
        return Comparison(current: current, previous: previous, readings: readings)
    }
}

// Deliberately whitelist aggregates. Even warnings and tool names can contain user-provided strings.
struct AIShareReport: Encodable {
    enum DockerDiscovery: String, Encodable { case excluded, listed, unavailable, notChecked }

    struct Coverage: Encodable {
        var checked = 0
        var excluded = 0
        var denied = 0
        var limited = 0
        var unavailable = 0

        init(_ reports: [AIReport]) {
            for report in reports {
                for entry in report.coverage {
                    switch entry.state {
                    case .checked: checked += 1
                    case .excluded: excluded += 1
                    case .denied: denied += 1
                    case .limited: limited += 1
                    case .unavailable: unavailable += 1
                    }
                }
            }
        }
    }

    struct Summary: Encodable {
        let platform: String
        let category: AIKind
        let count: Int
        let allocatedBytes: Int64
    }
    let complete: Bool
    let checkedTargets: Int
    let mode: AIScanMode
    let dockerDiscovery: DockerDiscovery
    let skippedContainers: Int
    let coverage: Coverage
    let summaries: [Summary]

    init(reports: [AIReport], incomplete: Bool, mode: AIScanMode, dockerDiscovery: DockerDiscovery,
         skippedContainers: Int = 0) {
        self.mode = mode
        self.dockerDiscovery = dockerDiscovery
        self.skippedContainers = skippedContainers
        coverage = Coverage(reports)
        let accountedFor = dockerDiscovery == .excluded || dockerDiscovery == .listed
        complete = accountedFor && !incomplete && !reports.isEmpty && reports.allSatisfy(AIHistory.complete)
        checkedTargets = reports.count
        summaries = [true, false].flatMap { local -> [Summary] in
            let items = reports.filter { ($0.target == .mac) == local }.flatMap(\.items)
            let groups = Dictionary(grouping: items, by: \.kind)
            let sizes = AIAllocation(items)
            return AIKind.allCases.compactMap { kind in
                guard let group = groups[kind] else { return nil }
                return Summary(platform: local ? "Mac" : "Docker", category: kind, count: group.count,
                               allocatedBytes: sizes.total(group))
            }
        }
    }
}
