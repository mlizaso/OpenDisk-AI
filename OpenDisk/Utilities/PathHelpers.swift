import Foundation

extension String {
    var directoryPrefix: String {
        hasSuffix("/") ? self : self + "/"
    }
}

extension Set where Element == String {
    // Check collected folder boundaries without comparing every row with
    // every queued path. Paths here are lexical and already absolute.
    func containsPathOrAncestor(of path: String) -> Bool {
        guard !isEmpty else { return false }
        if contains(path) || (path.hasPrefix("/") && contains("/")) { return true }
        let bytes = path.utf8
        for index in bytes.indices.dropFirst() where bytes[index] == UInt8(ascii: "/") {
            if contains(String(decoding: bytes[..<index], as: UTF8.self)) { return true }
        }
        return false
    }
}
