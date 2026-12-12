import Foundation

enum ProtectedPaths {
    private static let systemRoots: Set<String> = [
        "/", "/System", "/Library", "/usr", "/bin", "/sbin", "/private",
        "/etc", "/var", "/tmp", "/cores", "/opt", "/dev", "/Network",
        "/Volumes", "/Applications", "/Users",
        "/System/Volumes", "/System/Applications", "/System/Library",
    ]

    static func reason(for path: String) -> String? {
        let original = normalized(path)
        let data = "/System/Volumes/Data"
        let p = original.lowercased().hasPrefix(data.lowercased() + "/") ? String(original.dropFirst(data.count)) : original

        if p == "/" { return "is the disk root and can't be deleted" }
        if systemRoots.contains(where: { $0.caseInsensitiveCompare(p) == .orderedSame }) {
            return "is a macOS system folder and can't be deleted"
        }

        let home = normalized(UserHome.path)
        if p.caseInsensitiveCompare(home) == .orderedSame { return "is your home folder and can't be deleted" }
        if p.caseInsensitiveCompare(home + "/Library") == .orderedSame { return "is your Library and can't be deleted" }

        switch parent(of: p).lowercased() {
        case "/users":          return "is a user account folder and can't be deleted"
        case "/volumes":        return "is a mounted volume and can't be deleted"
        case "/system/volumes": return "is a macOS system volume and can't be deleted"
        default: break
        }

        for root in systemRoots where root.lowercased().hasPrefix(p.lowercased() + "/") {
            return "contains macOS system files and can't be deleted"
        }
        if home.lowercased().hasPrefix(p.lowercased() + "/") { return "contains your home folder and can't be deleted" }

        return nil
    }

    static func isProtected(_ path: String) -> Bool { reason(for: path) != nil }

    private static func normalized(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private static func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }
}
