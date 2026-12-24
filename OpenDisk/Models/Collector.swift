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

        static func physicalPath(_ path: String) -> String {
            path.hasPrefix("/etc/") ? "/private" + path : MacAIService.physicalPath(path)
        }

        init?(_ file: CollectedFile) {
            let path = Self.physicalPath(file.path)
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

    // Serialize background walks so collecting many folders cannot launch an
    // unbounded number of simultaneous scans. Undo keeps the original baseline.
    private actor FolderChecks {
        func capture(_ file: CollectedFile, at queued: timespec) -> Int? {
            try? Collector.folderFingerprint(file, queued: queued)
        }
    }

    private struct Record: Equatable {
        var identity: Identity
        var folder: Task<Int?, Never>?
    }

    private let checks = FolderChecks()
    private var records: [String: Record] = [:]
    private var undoStack: [(items: [CollectedFile], records: [String: Record])] = []
    private static let maxUndo = 50

    // A child's content can change without touching the top folder. Include all
    // entries (also hidden ones and links), without following links or mounts.
    private nonisolated static func folderFingerprint(_ file: CollectedFile, queued: timespec? = nil) throws -> Int {
        let root = try MacAIService.Entry.read(Identity.physicalPath(file.path))
        guard root.isDirectory else { throw POSIXError(.ENOTDIR) }
        var hash = Hasher()
        var pending = [root]
        var verification: [MacAIService.Entry] = []
        while let entry = pending.popLast() {
            try Task.checkCancellation()
            guard entry.info.st_dev == root.info.st_dev else { throw POSIXError(.EXDEV) }
            // Fail closed if a writer changed anything before the queued
            // background walk reached it, including same-size in-place changes.
            let changed = entry.info.st_ctimespec
            if let queued, changed.tv_sec > queued.tv_sec ||
                (changed.tv_sec == queued.tv_sec && changed.tv_nsec > queued.tv_nsec) {
                throw POSIXError(.ESTALE)
            }
            hash.combine(entry.path)
            hash.combine(Identity(entry.info))
            if entry.isDirectory {
                pending += try entry.children().sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
            }
            if queued == nil { verification.append(entry) }
        }
        // Recheck the files and folders at the end of the removal walk, finishing
        // with the root. A missing or unreadable entry invalidates the whole tree.
        for entry in verification.reversed() { try entry.verifyUnchanged() }
        return hash.finalize()
    }

    var canUndo: Bool { !undoStack.isEmpty }

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var totalBytes: Int64 { estimatedBytes(for: items) }

    func estimatedBytes(for files: [CollectedFile]) -> Int64 {
        Self.estimate(files, records: records)
    }

    private static func estimate(_ files: [CollectedFile], records: [String: Record]) -> Int64 {
        var links: [Identity: (count: Int, bytes: Int64)] = [:]
        var total: Int64 = 0
        for file in files {
            if !file.isDirectory, let identity = records[file.path]?.identity, identity.linkCount > 1 {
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
        var record = Record(identity: identity)
        if file.isDirectory {
            var queued = timespec()
            guard clock_gettime(CLOCK_REALTIME, &queued) == 0 else {
                flagBlocked("Could not start checking “\(file.name)”.")
                return
            }
            record.folder = Task { [checks, queued] in await checks.capture(file, at: queued) }
            items.removeAll { $0.path.hasPrefix(file.path + "/") }
        }
        items.append(file)
        records[file.path] = record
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
        let previous = records
        change()
        guard items != before else { return }
        let retained = pathSet
        records = records.filter { retained.contains($0.key) }
        undoStack.append((before, previous))
        if undoStack.count > Self.maxUndo { undoStack.removeFirst() }
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        items = previous.items
        records = previous.records
    }

    func contains(path: String) -> Bool { items.contains { $0.path == path } }

    var pathSet: Set<String> { Set(items.lazy.map(\.path)) }

    // The review sheet can be opened before a large folder finishes indexing.
    // Removal independently requires this same baseline and a matching new walk.
    func incompleteFolders(in files: [CollectedFile]) async -> Set<String> {
        let reviewed = records
        var failed = Set<String>()
        for file in files where file.isDirectory {
            if await reviewed[file.path]?.folder?.value == nil || reviewed[file.path] != records[file.path] {
                failed.insert(file.path)
            }
        }
        return failed
    }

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

    private nonisolated static func remove(_ file: CollectedFile, expected: Identity?, folder: Int?) -> Removal {
        guard let expected, Identity(file) == expected else {
            return .failed(Failure(path: file.path, error: "The item changed or is no longer available.", needsReview: true))
        }
        if file.isDirectory {
            guard let folder, (try? folderFingerprint(file)) == folder, Identity(file) == expected else {
                return .failed(Failure(path: file.path,
                    error: "Folder contents changed or could not be fully checked.", needsReview: true))
            }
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
        let reviewed = records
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
                guard let device = reviewed[file.path]?.identity.device, seen.insert(device).inserted else { continue }
                let path = (file.path as NSString).deletingLastPathComponent
                let bytes = VolumeAttributes.deviceID(ofPath: path) == device ? freeSpace(path) : nil
                samples.append((device, path, bytes))
            }
            return samples
        }.value

        for (index, file) in targets.enumerated() {
            deletionProgress = DeletionProgress(currentName: file.name, completed: index, total: targets.count)
            let original = reviewed[file.path]?.identity
            let expected = original.map { updatedLinks[$0] ?? $0 }
            let folder = await reviewed[file.path]?.folder?.value
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.remove(file, expected: expected, folder: folder)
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
        let result = Result(estimatedBytes: Self.estimate(deleted, records: reviewed), deletedCount: deleted.count,
                            failures: failures, volumes: volumes)

        // Leave unchecked and newly collected items alone. Never rebind a stale path for retry.
        let removed = Set(deleted.map(\.path)).union(failures.filter(\.needsReview).map(\.path))
        items.removeAll { removed.contains($0.path) && records[$0.path] == reviewed[$0.path] }
        let retained = pathSet
        records = records.filter { retained.contains($0.key) }.mapValues { record in
            var next = record
            next.identity = updatedLinks[record.identity] ?? record.identity
            return next
        }
        deletionProgress = nil
        undoStack.removeAll()
        deletionResult = result
        return result
    }
}
