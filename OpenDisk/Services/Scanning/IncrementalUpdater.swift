import Darwin
import Foundation
import Synchronization

enum IncrementalUpdater {
    static func apply(
        _ changes: FSEventsChangeJournal.Changes,
        to tree: borrowing Mutex<FileTree>,
        rootPath: String,
        allowedDevices: Set<dev_t>,
        newInodesSince capturedAt: Date,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        // The selected folder can be replaced on the same device while waiting
        // for the journal. A rename of its parent may leave no events inside it.
        guard let root = VolumeAttributes.directoryIdentity(ofPath: rootPath),
              tree.withLock({ $0.identity(of: FileTree.rootID) }) == root.key else { return false }
        let reader = BulkDirectoryReader()
        let hardLinks = HardLinkPolicy(
            known: tree.withLock { $0.hardLinkKeys }, capturedAt: capturedAt
        )

        let changed = Set(changes.changedDirectories + changes.subtreesToRescan)
        let retry = tree.withLock { $0.takeUnreadablePaths(rootPath: rootPath) }.filter { !changed.contains($0) }
        let directories = (changes.changedDirectories + retry).map { ($0, false) }
        let subtrees = changes.subtreesToRescan.map { ($0, true) }
        var refreshed = Set<String>()
        for (path, recursive) in directories + subtrees {
            if isCancelled() { return false }
            guard let target = resolveTarget(at: path, rootPath: rootPath, in: tree) else { continue }
            let consistent: Bool
            if recursive && target.path == path {
                tree.withLock { $0.removeAllChildren(of: target.node) }
                consistent = await adoptScannedSubtree(
                    ofPath: path, under: target.node, tree: tree, allowedDevices: allowedDevices,
                    hardLinks: hardLinks, metrics: metrics, isCancelled: isCancelled
                )
            } else {
                // A batch can contain thousands of paths under one deleted folder.
                guard refreshed.insert(target.path).inserted else { continue }
                consistent = await updateDirectory(
                    at: target.path, node: target.node, tree: tree, reader: reader,
                    allowedDevices: allowedDevices, hardLinks: hardLinks, metrics: metrics, isCancelled: isCancelled
                )
            }
            guard consistent else { return false }
        }

        guard !isCancelled(), refreshFileSizes(in: tree, rootPath: rootPath) else { return false }
        tree.withLock { $0.finishIncrementalUpdate() }
        return true
    }

    private static func refreshFileSizes(in tree: borrowing Mutex<FileTree>, rootPath: String) -> Bool {
        let candidates = tree.withLock { current in
            current.filesToRemeasure().map {
                (id: $0, path: current.path(of: $0, rootPath: rootPath), key: current.identity(of: $0))
            }
        }
        var updates: [(id: FileTree.NodeID, size: Int64)] = []
        for candidate in candidates {
            var info = stat()
            guard lstat(candidate.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  candidate.key == FileTree.HardLinkKey(device: info.st_dev, fileID: info.st_ino)
            else { return false }
            updates.append((candidate.id, Int64(info.st_blocks) * 512))
        }
        tree.withLock { current in
            for update in updates {
                current.updateAllocatedSize(of: update.id, to: update.size)
            }
        }
        return true
    }

    private static func resolveTarget(
        at path: String, rootPath: String, in tree: borrowing Mutex<FileTree>
    ) -> (node: FileTree.NodeID, path: String)? {
        let prefix = rootPath.directoryPrefix
        guard path == rootPath || path.hasPrefix(prefix) else { return nil }
        // The journal can mention a directory without its parent. If that
        // directory is new or gone, refresh the nearest surviving parent so
        // the cached listing gains or loses the entire branch.
        var candidate = path
        while candidate != rootPath && candidate.hasPrefix(prefix) {
            let cached = tree.withLock { current -> (FileTree.NodeID, FileTree.HardLinkKey?)? in
                guard let id = current.nodeID(forPath: candidate, rootPath: rootPath),
                      current.isDirectory(id) else { return nil }
                return (id, current.identity(of: id))
            }
            if let (id, expected) = cached {
                guard !VolumeAttributes.isVolumeRoot(candidate) else { return nil }
                var info = stat()
                if lstat(candidate, &info) == 0 {
                    let observed = FileTree.HardLinkKey(device: info.st_dev, fileID: info.st_ino)
                    // At a firmlink, bulk listings can report the parent's
                    // device. The reader enforces the allowed devices there.
                    let replaced = expected?.device == observed.device && expected != observed
                    if info.st_mode & S_IFMT == S_IFDIR && !replaced { return (id, candidate) }
                } else if errno != ENOENT && errno != ENOTDIR {
                    // Let the reader report permission failures for retry.
                    return (id, candidate)
                }
            }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        return (FileTree.rootID, rootPath)
    }

    private static func updateDirectory(
        at path: String,
        node: FileTree.NodeID,
        tree: borrowing Mutex<FileTree>,
        reader: BulkDirectoryReader,
        allowedDevices: Set<dev_t>,
        hardLinks: HardLinkPolicy,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let outcome = reader.read(directoryAt: path, allowedDevices: allowedDevices)
        if outcome.needsRetry {
            metrics.addUnreadable()
            tree.withLock { $0.markUnreadable(node) }
        }
        guard case .contents(let contents, let device) = outcome else {
            tree.withLock { $0.removeAllChildren(of: node) }
            return true
        }

        let prefix = path.directoryPrefix
        for file in contents.files where file.linkCount > 1 && file.fileID > 0 {
            let key = FileTree.HardLinkKey(device: device, fileID: file.fileID)
            guard hardLinks.allows(key, at: prefix + file.name) else { return false }
        }

        var newSubdirectories: [(name: String, id: FileTree.NodeID)] = []
        var updatedBytes: Int64 = 0

        tree.withLock { current in
            var survivingDirectories: [String: FileTree.NodeID] = [:]
            for child in current.children(of: node) where current.isDirectory(child) {
                survivingDirectories[current.name(of: child)] = child
            }
            current.removeAllChildren(of: node)

            for file in contents.files {
                current.addScannedFile(file, under: node, device: device)
                updatedBytes += file.size
            }
            for (name, fileID) in contents.subdirectories {
                let key = FileTree.HardLinkKey(device: device, fileID: fileID)
                if let existing = survivingDirectories[name], current.identity(of: existing) == key {
                    current.link(existing, under: node)
                } else {
                    let id = current.addScannedDirectory(name: name, under: node, key: key)
                    newSubdirectories.append((name, id))
                }
            }
            for name in contents.mountPointNames {
                current.addNode(name: name, parent: node, size: 0, isDirectory: true)
            }
        }

        metrics.add(
            bytes: updatedBytes,
            items: contents.files.count + contents.subdirectories.count
        )

        for (name, id) in newSubdirectories {
            if isCancelled() { return true }
            let consistent = await adoptScannedSubtree(
                ofPath: prefix + name, under: id, tree: tree,
                allowedDevices: allowedDevices, hardLinks: hardLinks,
                metrics: metrics, isCancelled: isCancelled
            )
            guard consistent else { return false }
        }
        return true
    }

    private static func adoptScannedSubtree(
        ofPath path: String,
        under node: FileTree.NodeID,
        tree: borrowing Mutex<FileTree>,
        allowedDevices: Set<dev_t>,
        hardLinks: HardLinkPolicy,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let scanned = await TraversalScanner.scan(
            path: path, rootName: path, allowedDevices: allowedDevices,
            metrics: metrics, isCancelled: isCancelled
        )
        for (id, key) in scanned.hardLinkedNodes {
            guard hardLinks.allows(key, at: scanned.path(of: id)) else { return false }
        }
        tree.withLock { current in
            if scanned.isUnreadable(FileTree.rootID) { current.markUnreadable(node) }
            for child in scanned.children(of: FileTree.rootID) {
                current.adoptSubtree(from: scanned, otherNode: child, under: node)
            }
        }
        return true
    }

    private struct HardLinkPolicy {
        let known: Set<FileTree.HardLinkKey>
        let capturedAt: Date

        func allows(_ key: FileTree.HardLinkKey, at path: String) -> Bool {
            known.contains(key) || isCreated(afterCapture: path)
        }

        private func isCreated(afterCapture path: String) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            let birth = Double(info.st_birthtimespec.tv_sec)
                + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
            return birth > capturedAt.timeIntervalSince1970
        }
    }
}
