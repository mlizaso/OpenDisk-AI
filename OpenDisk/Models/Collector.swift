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
        var stopping = false
    }

    func stopAfterCurrentItem() {
        deletionProgress?.stopping = true
    }

    fileprivate struct Identity: Hashable {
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

        static func metadata(for file: CollectedFile) -> stat? {
            let path = Self.physicalPath(file.path)
            var info = stat()
            guard path.hasPrefix("/"), !ProtectedPaths.isProtected(path),
                  fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  (info.st_mode & S_IFMT) == (file.isDirectory ? S_IFDIR : S_IFREG) else { return nil }
            return info
        }

        static func matchesScan(_ file: CollectedFile, info: stat) -> Bool {
            let sameAllocation = file.size == info.st_blocks * 512
            if let expected = file.scanIdentity {
                guard expected == FileTree.HardLinkKey(device: info.st_dev, fileID: info.st_ino) else { return false }
                // The scanner credits only one name of a hard-linked file.
                return file.isDirectory || sameAllocation || (file.size == 0 && info.st_nlink > 1)
            }
            // Small files may have no saved ID. Reject a stale size even then.
            // Manual callers can supply logical bytes, and links are remeasured.
            return file.isDirectory || info.st_nlink > 1 || sameAllocation || file.size == info.st_size
        }

        init?(_ file: CollectedFile) {
            guard let info = Self.metadata(for: file) else { return nil }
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
    fileprivate actor FolderChecks {
        func capture(_ file: CollectedFile, at queued: timespec) -> FolderSummary? {
            try? Collector.checkFolder(file, queued: queued).summary
        }
    }

    fileprivate struct FolderSummary {
        var fingerprint = 0
        var downloadKind: CleanableCacheCatalog.Kind?
        var exclusiveBytes: Int64 = 0
        var links: [Identity: (count: Int, bytes: Int64)] = [:]
        var originalLinks: [Identity: Identity] = [:]

        // Keep only this folder's descriptor-verified changes, even across
        // multiple reviews. Never take a fresh baseline from a surviving path.
        mutating func apply(_ updates: [Identity: Identity]) {
            for (identity, usage) in links {
                guard let next = updates[identity] else { continue }
                links.removeValue(forKey: identity)
                links[next] = usage
                let original = originalLinks.removeValue(forKey: identity) ?? identity
                originalLinks[next] = original
            }
        }
    }

    @MainActor
    @Observable
    fileprivate final class FolderCheck {
        var summary: FolderSummary?
        @ObservationIgnored private(set) var pending: Task<Void, Never>?

        init(_ file: CollectedFile, at queued: timespec, checks: FolderChecks) {
            pending = Task { [weak self] in
                let summary = await checks.capture(file, at: queued)
                self?.summary = summary
                self?.pending = nil
            }
        }

        deinit { pending?.cancel() }
    }

    private struct Record: Equatable {
        var identity: Identity
        let linkedBytes: Int64?
        var folder: FolderCheck?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity == rhs.identity && lhs.folder === rhs.folder
        }
    }

    private let checks = FolderChecks()
    private var records: [String: Record] = [:]
    private var undoStack: [(items: [CollectedFile], records: [String: Record])] = []
    private static let maxUndo = 50

    private struct CheckedEntry {
        let path: String
        let parent: Int?
        var identity: Identity
    }

    // Only the final walk keeps a manifest. A child's content can change without
    // touching the top folder, so include hidden entries and links, without
    // following links or mounts.
    private nonisolated static func checkFolder(_ file: CollectedFile, queued: timespec? = nil,
                                                originalLinks: [Identity: Identity] = [:],
                                                priorLinks: [Identity: Identity] = [:]) throws
        -> (summary: FolderSummary, entries: [CheckedEntry]) {
        let root = try MacAIService.Entry.read(Identity.physicalPath(file.path))
        guard root.isDirectory else { throw POSIXError(.ENOTDIR) }
        var hash = Hasher()
        var summary = FolderSummary()
        var pending: [(MacAIService.Entry, Int?)] = [(root, nil)]
        var entries: [CheckedEntry] = []
        while let (entry, parent) = pending.popLast() {
            try Task.checkCancellation()
            guard entry.info.st_dev == root.info.st_dev else { throw POSIXError(.EXDEV) }
            // Fail closed if a writer changed anything before the queued
            // background walk reached it, including same-size in-place changes.
            let changed = entry.info.st_ctimespec
            if let queued, changed.tv_sec > queued.tv_sec ||
                (changed.tv_sec == queued.tv_sec && changed.tv_nsec > queued.tv_nsec) {
                throw POSIXError(.ESTALE)
            }
            let identity = Identity(entry.info)
            hash.combine(entry.path)
            // A previously removed name in this batch can change a linked
            // file's ctime and link count. Only substitute an exact match for
            // the post-unlink identity read from the open file descriptor.
            let beforeBatch = originalLinks[identity] ?? identity
            hash.combine(priorLinks[beforeBatch] ?? beforeBatch)
            let index = entries.count
            if queued == nil {
                entries.append(CheckedEntry(path: entry.path, parent: parent, identity: identity))
            } else if entry.isFile {
                if summary.downloadKind != .model, AIRule.standaloneModel(named: entry.name) != nil {
                    summary.downloadKind = .model
                }
                let bytes = entry.info.st_blocks * 512
                if identity.linkCount > 1 {
                    summary.links[identity, default: (0, bytes)].count += 1
                } else {
                    summary.exclusiveBytes += bytes
                }
            }
            if entry.isDirectory {
                // A queued ancestor can hide an entire download store.
                if queued != nil, summary.downloadKind != .model,
                   let kind = CleanableCacheCatalog.downloadRoot(entry.path, named: entry.name) {
                    summary.downloadKind = kind
                }
                let children = try entry.children().sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
                for child in children { pending.append((child, index)) }
            }
        }
        // Recheck the files and folders at the end of the removal walk, finishing
        // with the root. A missing or unreadable entry invalidates the whole tree.
        for entry in entries.reversed() {
            try Task.checkCancellation()
            let current = try MacAIService.Entry.read(entry.path)
            guard Identity(current.info) == entry.identity else { throw POSIXError(.ESTALE) }
        }
        summary.fingerprint = hash.finalize()
        return (summary, entries)
    }

    var canUndo: Bool { !undoStack.isEmpty }

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var totalBytes: Int64 { estimatedBytes(for: items) }

    func estimatedBytes(for files: [CollectedFile]) -> Int64 {
        Self.estimate(files, records: records)
    }

    func formattedSize(for file: CollectedFile) -> String {
        // A partial scan may have missed some bytes. Prefer the finished
        // folder check, and account for names removed in earlier batches.
        guard let record = records[file.path],
              (record.linkedBytes != nil && record.identity.linkCount == 1)
                || ((file.scanIdentity != nil || file.size == 0) && record.folder?.summary != nil)
                || record.folder?.summary?.originalLinks.isEmpty == false else { return file.formattedSize }
        return ByteFormatter.formatFileSize(estimatedBytes(for: [file]))
    }

    private static func estimate(_ files: [CollectedFile], records: [String: Record]) -> Int64 {
        var links: [Identity: (count: Int, bytes: Int64, measured: Bool)] = [:]
        var total: Int64 = 0
        for file in files {
            let record = records[file.path]
            if let summary = record?.folder?.summary,
               file.scanIdentity != nil || file.size == 0 || !summary.links.isEmpty {
                // The scanner credits one arbitrary name with each allocation.
                // Split shared allocations using the existing baseline walk.
                total += summary.exclusiveBytes
                for (identity, usage) in summary.links {
                    let count = links[identity]?.count ?? 0
                    links[identity] = (count + usage.count, usage.bytes, true)
                }
            } else if let record, let allocated = record.linkedBytes {
                let group = links[record.identity] ?? (0, 0, false)
                // Only standalone names may report a matching logical size.
                // A checked folder or a stale scan always uses allocated blocks.
                let measured = group.measured || file.size == 0 || allocated == 0 || file.size != record.identity.size
                links[record.identity] = (group.count + 1, measured ? allocated : file.size, measured)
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

    @discardableResult
    func add(_ file: CollectedFile) -> Bool { add([file]) }

    @discardableResult
    func add(_ files: [CollectedFile]) -> Bool {
        recordingUndo {
            var folders = Set(items.lazy.filter(\.isDirectory).map(\.path))
            let previousCount = folders.count
            var queued = timespec()
            let timed = clock_gettime(CLOCK_REALTIME, &queued) == 0
            for file in files {
                guard !file.path.hasPrefix("::"), records[file.path] == nil,
                      !folders.containsPathOrAncestor(of: file.path) else { continue }
                if let reason = ProtectedPaths.reason(for: file.path) {
                    flagBlocked("“\(file.name)” \(reason)")
                    continue
                }
                guard let info = Identity.metadata(for: file) else {
                    if file.scanIdentity != nil || FileManager.default.fileExists(atPath: file.path) {
                        flagBlocked("“\(file.name)” changed or is a link. Rescan to check it.")
                    }
                    continue
                }
                guard Identity.matchesScan(file, info: info) else {
                    flagBlocked("“\(file.name)” changed since the scan. Rescan before collecting it.")
                    continue
                }
                if file.isDirectory {
                    guard timed else {
                        flagBlocked("Could not start checking “\(file.name)”.")
                        continue
                    }
                    folders.insert(file.path)
                }
                let linkedBytes: Int64? = !file.isDirectory && info.st_nlink > 1 ? info.st_blocks * 512 : nil
                records[file.path] = Record(identity: Identity(info), linkedBytes: linkedBytes)
                items.append(file)
            }
            guard folders.count != previousCount else { return }
            // A parent may arrive last in a large drop. Collapse once and only
            // start background walks for the surviving folders.
            items.removeAll { folders.containsPathOrAncestor(of: ($0.path as NSString).deletingLastPathComponent) }
            for file in items where file.isDirectory && records[file.path]?.folder == nil {
                records[file.path]?.folder = FolderCheck(file, at: queued, checks: checks)
            }
        }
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

    @discardableResult
    private func recordingUndo(_ change: () -> Void) -> Bool {
        let before = items
        let previous = records
        change()
        guard items != before else { return false }
        let retained = pathSet
        records = records.filter { retained.contains($0.key) }
        undoStack.append((before, previous))
        if undoStack.count > Self.maxUndo { undoStack.removeFirst() }
        return true
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        items = previous.items
        records = previous.records
    }

    func contains(path: String) -> Bool { records[path] != nil }

    var pathSet: Set<String> { Set(items.lazy.map(\.path)) }

    // The review sheet can be opened before a large folder finishes indexing.
    // Removal independently requires this same baseline and a matching new walk.
    func incompleteFolders(in files: [CollectedFile]) async -> Set<String> {
        let reviewed = records
        var failed = Set<String>()
        for file in files where file.isDirectory {
            let folder = reviewed[file.path]?.folder
            await folder?.pending?.value
            if folder?.summary == nil || reviewed[file.path] != records[file.path] {
                failed.insert(file.path)
            }
        }
        return failed
    }

    func folderReview(in files: [CollectedFile]) async
        -> (selected: Set<String>, unavailable: Set<String>, modelFolders: Set<String>, downloadFolders: Set<String>) {
        let folders = files.filter(\.isDirectory)
        let unavailable = await incompleteFolders(in: folders)
        var modelFolders = Set<String>()
        var downloadFolders = Set<String>()
        for folder in folders {
            let kind = records[folder.path]?.folder?.summary?.downloadKind
            if kind == .model { modelFolders.insert(folder.path) }
            if kind == .download { downloadFolders.insert(folder.path) }
        }
        var selected = CleanableCacheCatalog.defaultSelection(in: folders)
        selected.subtract(unavailable)
        selected.subtract(modelFolders)
        selected.subtract(downloadFolders)
        return (selected, unavailable, modelFolders, downloadFolders)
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
        let skippedCount: Int
    }

    private enum Removal {
        case deleted(linkChanges: [Identity: Identity])
        case failed(Failure)
    }

    // Never recursively remove a path after reviewing it. Bind each operation
    // to its checked parent and let the kernel refuse any nonempty directory.
    private nonisolated static func unlinkEntry(_ entry: CheckedEntry, expected: Identity, parent: Identity?) throws
        -> (remainingLink: Identity?, parent: Identity?) {
        let path = entry.path as NSString
        let directory = open(path.deletingLastPathComponent, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        var info = stat()
        if let parent {
            guard fstat(directory, &info) == 0, Identity(info) == parent else { throw POSIXError(.ESTALE) }
        }

        let name = path.lastPathComponent
        let type = expected.mode & S_IFMT
        let descriptor = type == S_IFREG && expected.linkCount > 1
            ? openat(directory, name, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW) : -1
        defer { if descriptor >= 0 { close(descriptor) } }
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, Identity(info) == expected else {
            throw POSIXError(.ESTALE)
        }
        guard unlinkat(directory, name, type == S_IFDIR ? AT_REMOVEDIR : 0) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        // Removing a child changes the parent's metadata. Only trust updates
        // sampled from the same open directory and hard-link descriptors.
        let updatedParent = parent != nil && fstat(directory, &info) == 0 ? Identity(info) : nil
        return (expected.afterUnlink(descriptor: descriptor), updatedParent)
    }

    private nonisolated static func remove(_ file: CollectedFile, expected: Identity?, folder: FolderSummary?,
                                           originalLinks: [Identity: Identity],
                                           beforeRemoval: @Sendable (String) throws -> Void) -> Removal {
        guard let expected, Identity(file) == expected else {
            return .failed(Failure(path: file.path, error: "The item changed or is no longer available.", needsReview: true))
        }
        var entries: [CheckedEntry]
        if file.isDirectory {
            guard let folder, let check = try? checkFolder(file, originalLinks: originalLinks, priorLinks: folder.originalLinks),
                  check.summary.fingerprint == folder.fingerprint,
                  check.entries.first?.identity == expected else {
                return .failed(Failure(path: file.path,
                    error: "Folder contents changed or could not be fully checked.", needsReview: true))
            }
            entries = check.entries
        } else {
            entries = [CheckedEntry(path: Identity.physicalPath(file.path), parent: nil, identity: expected)]
        }
        var updatedLinks: [Identity: Identity] = [:]
        var partial = false
        do {
            for index in entries.indices.reversed() {
                let entry = entries[index]
                try beforeRemoval(entry.path)
                try Task.checkCancellation()
                let identity = updatedLinks[entry.identity] ?? entry.identity
                let result = try unlinkEntry(entry, expected: identity, parent: entry.parent.map { entries[$0].identity })
                if let parent = entry.parent {
                    partial = true
                    guard let updated = result.parent else { throw POSIXError(.ESTALE) }
                    entries[parent].identity = updated
                }
                if let remaining = result.remainingLink { updatedLinks[entry.identity] = remaining }
            }
            return .deleted(linkChanges: updatedLinks)
        } catch {
            let changed = (error as? POSIXError)?.code == .ESTALE || Identity(file) != expected
            var reason = changed ? "The item changed or is no longer available." : error.localizedDescription
            if partial {
                reason = "Some folder contents were already deleted. " + reason
                if !updatedLinks.isEmpty {
                    reason += " If other items share those hard links, remove them from the Collector and add them again after the rescan."
                }
            }
            return .failed(Failure(path: file.path, error: reason, needsReview: partial || changed))
        }
    }

    @discardableResult
    func deleteAll(includedPaths: Set<String>? = nil,
                   beforeRemoval: @escaping @Sendable (String) throws -> Void = { _ in }) async -> Result {
        let targets = items.filter { includedPaths?.contains($0.path) ?? true }
        guard !targets.isEmpty, deletionProgress == nil else {
            return Result(estimatedBytes: 0, deletedCount: 0, failures: [], volumes: [], skippedCount: 0)
        }
        let reviewed = records
        var deleted: [CollectedFile] = []
        var failures: [Failure] = []
        var updatedLinks: [Identity: Identity] = [:]
        var originalLinks: [Identity: Identity] = [:]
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

        // The review sheet normally already awaited these checks. A direct
        // subset removal may also affect pending, unchecked folders on this device.
        var linkedDevices = Set<dev_t>()
        for file in targets {
            guard !Task.isCancelled, deletionProgress?.stopping == false else { break }
            guard let record = reviewed[file.path] else { continue }
            await record.folder?.pending?.value
            if record.linkedBytes != nil || record.folder?.summary?.links.isEmpty == false {
                linkedDevices.insert(record.identity.device)
            }
        }
        if !linkedDevices.isEmpty {
            for record in reviewed.values where linkedDevices.contains(record.identity.device) {
                guard !Task.isCancelled, deletionProgress?.stopping == false else { break }
                await record.folder?.pending?.value
            }
        }

        // Once a folder is in progress, finish its checked entries. Stopping
        // midway would leave a partially removed tree and invalidate its review.
        for (index, file) in targets.enumerated() {
            guard !Task.isCancelled, deletionProgress?.stopping == false else { break }
            deletionProgress = DeletionProgress(currentName: file.name, completed: index, total: targets.count)
            let original = reviewed[file.path]?.identity
            let expected = original.map { updatedLinks[$0] ?? $0 }
            let folder = reviewed[file.path]?.folder?.summary
            let outcome = await Task.detached(priority: .userInitiated) { [originalLinks] in
                Self.remove(file, expected: expected, folder: folder, originalLinks: originalLinks,
                            beforeRemoval: beforeRemoval)
            }.value
            switch outcome {
            case .deleted(let changes):
                deleted.append(file)
                for (previous, current) in changes {
                    let baseline = originalLinks.removeValue(forKey: previous) ?? previous
                    updatedLinks[baseline] = current
                    originalLinks[current] = baseline
                }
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
                            failures: failures, volumes: volumes, skippedCount: targets.count - deleted.count - failures.count)

        // Leave unchecked and newly collected items alone. Never rebind a stale path for retry.
        let removed = Set(deleted.map(\.path)).union(failures.filter(\.needsReview).map(\.path))
        items.removeAll { removed.contains($0.path) && records[$0.path] == reviewed[$0.path] }
        let retained = pathSet
        records = records.filter { retained.contains($0.key) }.mapValues { record in
            var next = record
            next.identity = updatedLinks[record.identity] ?? record.identity
            if !updatedLinks.isEmpty, record.folder?.summary?.links.isEmpty == false {
                record.folder?.summary?.apply(updatedLinks)
            }
            return next
        }
        deletionProgress = nil
        if !deleted.isEmpty || !failures.isEmpty { undoStack.removeAll() }
        deletionResult = result
        return result
    }
}
