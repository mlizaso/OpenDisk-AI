import Foundation

// Group only the conventional name-00001-of-00003.ext form. These are
// observations from a scan, not an integrity check or a deletion unit.
struct AISplitModel: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let target: String
        let stem: Data
        let fileExtension: String
        let expected: Int
    }

    let id: ID
    let parts: [AIItem]
    let bytes: Int64
    let missing: String?

    var name: String {
        let path = String(decoding: id.stem, as: UTF8.self)
        return (path as NSString).lastPathComponent + "." + id.fileExtension
    }

    static func part(_ item: AIItem) -> (id: ID, number: Int)? {
        guard item.tool == AIRule.standaloneModelTool, item.kind == .models else { return nil }
        let path = item.path
        guard let dot = path.lastIndex(of: ".") else { return nil }
        let ext = String(path[path.index(after: dot)...])
        guard ["safetensors", "gguf"].contains(ext.lowercased()) else { return nil }
        func number(_ field: Substring) -> Int? {
            guard field.utf8.count == 5, field.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(field)
        }
        let base = path[..<dot]
        guard let last = base.lastIndex(of: "-"), let count = number(base[base.index(after: last)...]),
              count > 1, base[..<last].hasSuffix("-of") else { return nil }
        let numbered = base[..<last].dropLast(3)
        guard let start = numbered.lastIndex(of: "-"),
              let index = number(numbered[numbered.index(after: start)...]),
              index > 0, index <= count else { return nil }
        let stem = numbered[..<start]
        guard !stem.isEmpty, !stem.hasSuffix("/") else { return nil }
        // Linux can have distinct paths with equivalent Unicode spellings.
        let id = ID(target: item.target.id, stem: Data(stem.utf8), fileExtension: ext, expected: count)
        return (id, index)
    }

    static func groups(in stores: [AIModelStore]) -> [Self] {
        var buckets = [ID: [Int: AIItem]]()
        for store in stores where store.isStandalone {
            if Task.isCancelled { return [] }
            guard let part = part(store.item) else { continue }
            buckets[part.id, default: [:]][part.number] = store.item
        }
        return buckets.map { key, indexed in
            let numbers = indexed.keys.sorted()
            let files = numbers.compactMap { indexed[$0] }
            return Self(id: key, parts: files, bytes: files.totalBytes,
                        missing: gaps(in: numbers, expected: key.expected))
        }.sorted {
            $0.bytes == $1.bytes ? $0.parts[0].id < $1.parts[0].id : $0.bytes > $1.bytes
        }
    }

    // Walk observed numbers only. A filename advertising 99,999 parts
    // should not allocate an array of every number we did not see.
    private static func gaps(in numbers: [Int], expected: Int) -> String? {
        var first = 1
        var ranges = [String]()
        for next in numbers + [expected + 1] {
            if next > first {
                if ranges.count == 4 { ranges.append("…"); break }
                ranges.append(next == first + 1 ? "\(first)" : "\(first)–\(next - 1)")
            }
            first = next + 1
        }
        return ranges.isEmpty ? nil : ranges.joined(separator: ", ")
    }
}
