import CryptoKit
import Foundation

struct AIHistory: Codable, Sendable {
    struct Sample: Codable, Sendable {
        let key: String
        let time: Date
        let tools: [String: Int64]
        var bytes: Int64 { tools.values.reduce(0) { min(Int64.max - $0, $1) + $0 } }
    }

    private(set) var samples: [Sample] = []

    static func key(for target: AITarget, deep: Bool, roots: [String]) -> String {
        let scope = target == .mac ? [deep ? "deep" : "quick"] + roots.sorted() : []
        let input = ([target.id] + scope).joined(separator: "\0")
        return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }

    static func complete(_ report: AIReport) -> Bool {
        report.warnings.isEmpty && !report.coverage.contains { [.denied, .limited, .unavailable].contains($0.state) }
    }

    @discardableResult
    mutating func record(_ report: AIReport, key: String, time: Date = .now) -> Int64? {
        guard Self.complete(report) else { return nil }
        let previous = samples.last { $0.key == key && $0.time < time && time.timeIntervalSince($0.time) <= 30 * 86_400 }
        let sample = Sample(key: key, time: time,
                            tools: Dictionary(grouping: report.items, by: \.tool).mapValues(\.totalBytes))
        samples.append(sample)
        // Keep enough hourly readings to compare weeks, without keeping a file list.
        samples.removeAll { time.timeIntervalSince($0.time) > 30 * 86_400 }
        if samples.count > 4096 { samples.removeFirst(samples.count - 4096) }
        return previous.map { sample.bytes - $0.bytes }
    }

    func comparison(key: String, days: Int) -> (current: Sample, previous: Sample?)? {
        guard let current = samples.last(where: { $0.key == key }) else { return nil }
        let cutoff = current.time.addingTimeInterval(-Double(days) * 86_400)
        let previous = samples.last { $0.key == key && $0.time < current.time && $0.time <= cutoff }
        return (current, previous)
    }
}

// Deliberately whitelist aggregates. Even warnings and tool names can contain user-provided strings.
struct AIShareReport: Encodable {
    struct Summary: Encodable {
        let platform: String
        let category: AIKind
        let count: Int
        let allocatedBytes: Int64
    }
    let complete: Bool
    let checkedTargets: Int
    let summaries: [Summary]

    init(reports: [AIReport], incomplete: Bool) {
        complete = !incomplete && !reports.isEmpty && reports.allSatisfy(AIHistory.complete)
        checkedTargets = reports.count
        summaries = [true, false].flatMap { local -> [Summary] in
            let items = reports.filter { ($0.target == .mac) == local }.flatMap(\.items)
            let groups = Dictionary(grouping: items, by: \.kind)
            return AIKind.allCases.compactMap { kind in
                guard let group = groups[kind] else { return nil }
                return Summary(platform: local ? "Mac" : "Docker", category: kind, count: group.count,
                               allocatedBytes: group.totalBytes)
            }
        }
    }
}
