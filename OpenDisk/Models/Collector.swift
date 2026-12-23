import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class Collector {
    private(set) var items: [CollectedFile] = []
    private(set) var blockedNotice: String?
    private var noticeTask: Task<Void, Never>?
    private(set) var draggedProtectedReason: String?
    private var dragNoticeTask: Task<Void, Never>?

    private(set) var deletionProgress: DeletionProgress?
    // The automatic rescan can remove the Collector bar before its result is seen.
    private(set) var deletionResult: Result?
    private let freeSpace: @Sendable (String) -> Int64?

    init(freeSpace: @escaping @Sendable (String) -> Int64? = { path in
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path)
        return attributes?[.systemFreeSize] as? Int64
    }) {
        self.freeSpace = freeSpace
    }

    private(set) var draggingOut: [CollectedFile]?
    @ObservationIgnored var keepZones: [String: CGRect] = [:]
    private var dragOutTask: Task<Void, Never>?

    struct DeletionProgress: Equatable {
        var currentName: String
        var completed: Int
        var total: Int
    }

    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanoseconds: Int
        let linkCount: Int
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let mode: mode_t

        init?(_ file: CollectedFile) {
            let aliased = ["/tmp/", "/var/", "/etc/"].contains { file.path.hasPrefix($0) }
            let path = aliased ? "/private" + file.path : file.path
            var info = stat()
            guard path.hasPrefix("/"), !ProtectedPaths.isProtected(path),
                  fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  (info.st_mode & S_IFMT) == (file.isDirectory ? S_IFDIR : S_IFREG) else { return nil }
            self.init(info)
        }

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
            linkCount = Int(info.st_nlink)
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            mode = info.st_mode
        }

        // Only trust a post-unlink ctime from the same open file, never from another path.
        func afterUnlink(descriptor: Int32) -> Identity? {
            var info = stat()
            guard descriptor >= 0, fstat(descriptor, &info) == 0 else { return nil }
            let next = Identity(info)
            guard next.device == device, next.inode == inode, next.linkCount == linkCount - 1,
                  next.size == size, next.mode == mode, next.modifiedSeconds == modifiedSeconds,
                  next.modifiedNanoseconds == modifiedNanoseconds else { return nil }
            return next
        }
    }

    private var identities: [String: Identity] = [:]
    private var undoStack: [(items: [CollectedFile], identities: [String: Identity])] = []
    private static let maxUndo = 50

    var canUndo: Bool { !undoStack.isEmpty }

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var totalBytes: Int64 { estimatedBytes(for: items) }

    func estimatedBytes(for files: [CollectedFile]) -> Int64 {
        Self.estimate(files, identities: identities)
    }

    private static func estimate(_ files: [CollectedFile], identities: [String: Identity]) -> Int64 {
        var links: [Identity: (count: Int, bytes: Int64)] = [:]
        var total: Int64 = 0
        for file in files {
            if !file.isDirectory, let identity = identities[file.path], identity.linkCount > 1 {
                let group = links[identity] ?? (0, 0)
                links[identity] = (group.count + 1, max(group.bytes, file.size))
            } else {
                total += file.size
            }
        }
        for (identity, group) in links where group.count == identity.linkCount {
            total += group.bytes
        }
        return total
    }

    var formattedTotal: String { ByteFormatter.formatFileSize(totalBytes) }

    func add(_ files: [CollectedFile]) { recordingUndo { files.forEach(appendOne) } }

    func add(_ file: CollectedFile) { recordingUndo { appendOne(file) } }

    private func appendOne(_ file: CollectedFile) {
        guard !file.path.hasPrefix("::"),
              FileManager.default.fileExists(atPath: file.path),
              !items.contains(where: { $0.path == file.path }) else { return }
        if let reason = ProtectedPaths.reason(for: file.path) {
            flagBlocked("“\(file.name)” \(reason)")
            return
        }
        if items.contains(where: { $0.isDirectory && file.path.hasPrefix($0.path + "/") }) { return }
        guard let identity = Identity(file) else {
            flagBlocked("“\(file.name)” changed or is a link. Rescan to check it.")
            return
        }
        if file.isDirectory {
            items.removeAll { $0.path.hasPrefix(file.path + "/") }
        }
        items.append(file)
        identities[file.path] = identity
    }

    private func flagBlocked(_ message: String) {
        blockedNotice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.blockedNotice = nil
        }
    }

    func flagDraggedProtected(_ reason: String?) {
        dragNoticeTask?.cancel()
        draggedProtectedReason = reason
        guard reason != nil else { return }
        dragNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.draggedProtectedReason = nil
        }
    }

    func beginDragOut(_ files: [CollectedFile]) {
        dragOutTask?.cancel()
        draggingOut = files.filter { contains(path: $0.path) }
    }

    func endDragOut(operation: NSDragOperation) {
        guard draggingOut != nil else { return }
        guard operation.isEmpty else {
            let pending = draggingOut
            dragOutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.draggingOut == pending else { return }
                self.draggingOut = nil
            }
            return
        }
        resolveDragOut(droppedAt: nil)
    }

    func resolveDragOut(droppedAt location: CGPoint?) {
        dragOutTask?.cancel()
        guard let files = draggingOut else { return }
        draggingOut = nil
        if let location, keepZones.values.contains(where: { $0.contains(location) }) { return }
        let paths = Set(files.map(\.path))
        recordingUndo { items.removeAll { paths.contains($0.path) } }
    }

    func remove(_ file: CollectedFile) { recordingUndo { items.removeAll { $0.path == file.path } } }
    func clear() { recordingUndo { items.removeAll() } }

    private func recordingUndo(_ change: () -> Void) {
        let before = items
        let previous = identities
        change()
        guard items != before else { return }
        let retained = pathSet
        identities = identities.filter { retained.contains($0.key) }
        undoStack.append((before, previous))
        if undoStack.count > Self.maxUndo { undoStack.removeFirst() }
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        items = previous.items
        identities = previous.identities
    }

    func contains(path: String) -> Bool { items.contains { $0.path == path } }

    var pathSet: Set<String> { Set(items.lazy.map(\.path)) }

    struct Failure: Sendable {
        let path: String
        let error: String
        let needsReview: Bool
    }

    struct VolumeChange: Sendable {
        let path: String
        let before: Int64?
        let after: Int64?
        var delta: Int64? {
            guard let before, let after else { return nil }
            return after - before
        }
    }

    struct Result: Identifiable, Sendable {
        let id = UUID()
        let estimatedBytes: Int64
        let deletedCount: Int
        let failures: [Failure]
        let volumes: [VolumeChange]
    }

    private enum Removal {
        case deleted(remainingLink: Identity?)
        case failed(Failure)
    }

    private nonisolated static func remove(_ file: CollectedFile, expected: Identity?) -> Removal {
        guard let expected, Identity(file) == expected else {
            return .failed(Failure(path: file.path, error: "The item changed or is no longer available.", needsReview: true))
        }
        let descriptor = !file.isDirectory && expected.linkCount > 1
            ? open(file.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW) : -1
        defer { if descriptor >= 0 { close(descriptor) } }
        do {
            try FileManager.default.removeItem(atPath: file.path)
            return .deleted(remainingLink: expected.afterUnlink(descriptor: descriptor))
        } catch {
            return .failed(Failure(path: file.path, error: error.localizedDescription,
                                   needsReview: Identity(file) != expected))
        }
    }

    @discardableResult
    func deleteAll(includedPaths: Set<String>? = nil) async -> Result {
        let targets = items.filter { includedPaths?.contains($0.path) ?? true }
        guard !targets.isEmpty, deletionProgress == nil else {
            return Result(estimatedBytes: 0, deletedCount: 0, failures: [], volumes: [])
        }
        let reviewed = identities
        var deleted: [CollectedFile] = []
        var failures: [Failure] = []
        var updatedLinks: [Identity: Identity] = [:]
        let freeSpace = self.freeSpace
        deletionResult = nil
        deletionProgress = DeletionProgress(currentName: "", completed: 0, total: targets.count)
        // Measure the surviving parent once per device. Separate APFS volumes may share a pool.
        let samples = await Task.detached(priority: .userInitiated) {
            var seen = Set<dev_t>()
            var samples: [(device: dev_t, path: String, free: Int64?)] = []
            for file in targets {
                guard let device = reviewed[file.path]?.device, seen.insert(device).inserted else { continue }
                let path = (file.path as NSString).deletingLastPathComponent
                let bytes = VolumeAttributes.deviceID(ofPath: path) == device ? freeSpace(path) : nil
                samples.append((device, path, bytes))
            }
            return samples
        }.value

        for (index, file) in targets.enumerated() {
            deletionProgress = DeletionProgress(currentName: file.name, completed: index, total: targets.count)
            let original = reviewed[file.path]
            let expected = original.map { updatedLinks[$0] ?? $0 }
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.remove(file, expected: expected)
            }.value
            switch outcome {
            case .deleted(let remaining):
                deleted.append(file)
                if let original, let remaining { updatedLinks[original] = remaining }
            case .failed(let failure):
                failures.append(failure)
            }
        }

        let volumes = await Task.detached(priority: .userInitiated) {
            samples.map { sample in
                let sameDevice = VolumeAttributes.deviceID(ofPath: sample.path) == sample.device
                return VolumeChange(path: VolumeAttributes.mountPoint(ofVolumeContaining: sample.path) ?? sample.path,
                                    before: sample.free, after: sameDevice ? freeSpace(sample.path) : nil)
            }
        }.value
        let result = Result(estimatedBytes: Self.estimate(deleted, identities: reviewed), deletedCount: deleted.count,
                            failures: failures, volumes: volumes)

        // Leave unchecked and newly collected items alone. Never rebind a stale path for retry.
        let removed = Set(deleted.map(\.path)).union(failures.filter(\.needsReview).map(\.path))
        items.removeAll { removed.contains($0.path) && identities[$0.path] == reviewed[$0.path] }
        let retained = pathSet
        identities = identities.filter { retained.contains($0.key) }.mapValues { updatedLinks[$0] ?? $0 }
        deletionProgress = nil
        undoStack.removeAll()
        deletionResult = result
        return result
    }
}
