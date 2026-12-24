import Foundation
import Synchronization
import Testing
@testable import OpenDisk

@Suite("Hard links across incremental updates", .serialized)
struct HardLinkIncrementalTests {
    private let fileManager = FileManager.default

    private func withTemporaryTree(_ body: (URL) async throws -> Void) async throws {
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("HardLinkIncrementalTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }
        try await body(root)
    }

    private func makeDirectory(_ url: URL) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func writeFile(_ url: URL, bytes: Int) throws {
        try Data(repeating: 0x5A, count: bytes).write(to: url)
    }

    private func scan(_ root: URL) async -> FileTree {
        await TraversalScanner.scan(
            path: root.path, rootName: root.path,
            metrics: ScanMetrics(), isCancelled: { false }
        )
    }

    private func total(_ tree: FileTree) -> Int64 {
        var rolled = tree
        rolled.rollUpDirectorySizes()
        return rolled.size(of: FileTree.rootID)
    }

    private func applyChanges(
        changedDirectories: [URL] = [],
        subtreesToRescan: [URL] = [],
        to tree: FileTree,
        root: URL,
        capturedAt: Date = .distantFuture
    ) async throws -> (applied: Bool, tree: FileTree) {
        let device = try #require(VolumeAttributes.deviceID(ofPath: root.path))
        let live = Mutex(tree)
        let applied = await IncrementalUpdater.apply(
            FSEventsChangeJournal.Changes(
                changedDirectories: changedDirectories.map(\.path),
                subtreesToRescan: subtreesToRescan.map(\.path)
            ),
            to: live,
            rootPath: root.path,
            allowedDevices: [device],
            newInodesSince: capturedAt,
            metrics: ScanMetrics(),
            isCancelled: { false }
        )
        return (applied, live.withLock { $0 })
    }

    @Test("re-reading a directory with hard links matches a full scan")
    func rereadingDirectoryDoesNotDoubleCount() async throws {
        try await withTemporaryTree { root in
            let other = root.appendingPathComponent("other", isDirectory: true)
            try makeDirectory(other)
            let original = root.appendingPathComponent("original.bin")
            try writeFile(original, bytes: 40_000)
            try fileManager.linkItem(at: original, to: root.appendingPathComponent("sibling-link.bin"))
            try fileManager.linkItem(at: original, to: other.appendingPathComponent("far-link.bin"))
            try writeFile(root.appendingPathComponent("plain.bin"), bytes: 12_000)

            let initial = await scan(root)
            try writeFile(root.appendingPathComponent("touched.bin"), bytes: 4_000)

            let (applied, updated) = try await applyChanges(changedDirectories: [root, other], to: initial, root: root)

            #expect(applied)
            let rescanned = await scan(root)
            #expect(total(updated) == total(rescanned))
        }
    }

    @Test("repeated directory refreshes cache only live nodes and preserve hard links")
    func repeatedRefreshesKeepOnlyLiveNodes() async throws {
        try await withTemporaryTree { root in
            let folder = root.appendingPathComponent("nested", isDirectory: true)
            try makeDirectory(folder)
            let original = root.appendingPathComponent("original.bin")
            let link = folder.appendingPathComponent("link.bin")
            let removed = root.appendingPathComponent("removed.bin")
            try writeFile(original, bytes: 4096)
            try fileManager.linkItem(at: original, to: link)
            try writeFile(removed, bytes: 8192)
            var cached = await scan(root)
            try fileManager.removeItem(at: removed)
            let full = await scan(root)

            for _ in 0..<3 {
                let (applied, updated) = try await applyChanges(changedDirectories: [root], to: cached, root: root)
                #expect(applied)
                #expect(updated.nodeCount == full.nodeCount)
                cached = try #require(FileTree(serializedData: updated.serializedData()))
                #expect(cached.nodeCount == full.nodeCount)
                #expect(total(cached) == total(full))
                let first = try #require(cached.nodeID(forPath: original.path, rootPath: root.path))
                let second = try #require(cached.nodeID(forPath: link.path, rootPath: root.path))
                let key = try #require(cached.hardLinkKey(of: first))
                #expect(cached.hardLinkKey(of: second) == key)
            }
        }
    }

    @Test("Cached unreadable folders are retried even without another file event")
    func retryUnreadableDirectory() async throws {
        try await withTemporaryTree { root in
            let folder = root.appendingPathComponent("sessions")
            try makeDirectory(folder)
            let file = folder.appendingPathComponent("one.jsonl")
            try writeFile(file, bytes: 4096)
            // Rereading this sibling moves the unreadable folder during compaction.
            try writeFile(root.appendingPathComponent("sibling.bin"), bytes: 4096)
            let initial = await scan(root)
            try fileManager.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
            defer { try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            let full = await scan(root)
            let aliased = await TraversalScanner.scan(
                path: root.path, rootName: "/display", metrics: ScanMetrics(), isCancelled: { false }
            )
            let (applied, refreshed) = try await applyChanges(changedDirectories: [root, folder], to: initial, root: root)
            #expect(applied)
            let folderID = try #require(refreshed.nodeID(forPath: folder.path, rootPath: root.path))
            #expect(refreshed.isUnreadable(folderID))
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            for partial in [full, refreshed, aliased] {
                #expect(partial.nodeID(forPath: file.path, rootPath: root.path) == nil)
                let cached = try #require(FileTree(serializedData: partial.serializedData()))
                let (retried, result) = try await applyChanges(to: cached, root: root)
                #expect(retried)
                #expect(result.nodeID(forPath: file.path, rootPath: root.path) != nil)
                #expect(result.path(of: FileTree.rootID) == partial.path(of: FileTree.rootID))
                #expect(total(result) == total(initial))
            }
        }
    }

    @Test("a replaced scan root invalidates its cache even without journal events")
    func replacementRoot() async throws {
        try await withTemporaryTree { fixture in
            let root = fixture.appendingPathComponent("root")
            try makeDirectory(root)
            try writeFile(root.appendingPathComponent("old.txt"), bytes: 4096)
            let initial = await scan(root)
            let directory = fixture.appendingPathComponent("cache")
            let header = ScanCache.Header(eventID: 10, capturedAt: Date(), fullScanSeconds: 25)
            ScanCache.save(tree: initial, forRoot: root.path, header: header, in: directory)
            let snapshot = try #require(ScanCache.peek(forRoot: root.path, in: directory))
            let cached = try #require(snapshot.load())
            let unchanged = try await applyChanges(to: cached, root: root)
            #expect(unchanged.applied)

            try fileManager.moveItem(at: root, to: fixture.appendingPathComponent("previous"))
            try makeDirectory(root)
            try writeFile(root.appendingPathComponent("replacement.txt"), bytes: 8192)
            #expect(snapshot.load() == nil)
            let replaced = try await applyChanges(to: cached, root: root)
            #expect(!replaced.applied)
        }
    }

    @Test("matching cached scans use the journal and preserve the full scan duration")
    func matchingSnapshot() async throws {
        try await withTemporaryTree { fixture in
            let root = fixture.appendingPathComponent("root")
            let directory = fixture.appendingPathComponent("cache")
            try makeDirectory(root)
            let device = try #require(VolumeAttributes.deviceID(ofPath: root.path))
            let initial = await scan(root)
            let header = ScanCache.Header(eventID: 51, capturedAt: Date(), fullScanSeconds: 12)
            ScanCache.save(tree: initial, forRoot: root.path, header: header, in: directory)
            let snapshot = try #require(ScanCache.peek(forRoot: root.path, in: directory))
            try writeFile(root.appendingPathComponent("added"), bytes: 4096)
            let result = await ScanEngine.scanRootTree(
                path: root.path, rootName: root.path, allowedDevices: [device], metrics: ScanMetrics(),
                isCancelled: { false }, registerPartial: { _ in }, snapshot: snapshot
            ) { event, path, timeout in
                #expect(event == 51 && path == root.path && timeout == 6)
                return .init(changedDirectories: [path])
            }
            #expect(result.fullScanSeconds == 12)
            #expect(result.tree.child(of: FileTree.rootID, named: "added") != nil)
        }
    }

    @Test("a different cache capture cancels its pending journal and walks the folder afresh",
          arguments: [false, true])
    func snapshotRace(sameEvent: Bool) async throws {
        try await withTemporaryTree { fixture in
            let root = fixture.appendingPathComponent("root")
            let directory = fixture.appendingPathComponent("cache")
            try makeDirectory(root)
            let device = try #require(VolumeAttributes.deviceID(ofPath: root.path))
            let previous = root.appendingPathComponent("previous")
            try writeFile(previous, bytes: 4096)
            let oldTree = await scan(root)
            try fileManager.moveItem(at: previous, to: root.appendingPathComponent("current"))
            let current = await scan(root)
            let now = Date()
            let recent = ScanCache.Header(eventID: 51, capturedAt: now, fullScanSeconds: 60)
            ScanCache.save(tree: current, forRoot: root.path, header: recent, in: directory)
            let snapshot = try #require(ScanCache.peek(forRoot: root.path, in: directory))
            // An older background write completes between the header and tree reads.
            let older = ScanCache.Header(eventID: sameEvent ? 51 : 50, capturedAt: now.addingTimeInterval(-10),
                                         fullScanSeconds: 60)
            ScanCache.save(tree: oldTree, forRoot: root.path, header: older, in: directory)
            #expect(snapshot.load() == nil)
            let loaded = try #require(ScanCache.peek(forRoot: root.path, in: directory)?.load())
            #expect(loaded.child(of: FileTree.rootID, named: "previous") != nil)

            let cancelled = CancellationFlag()
            let result = await ScanEngine.scanRootTree(
                path: root.path, rootName: root.path, allowedDevices: [device], metrics: ScanMetrics(),
                isCancelled: { false }, registerPartial: { provider in
                    #expect(cancelled.isCancelled)
                    #expect(provider().nodeCount == 1)
                }, snapshot: snapshot
            ) { _, _, _ in
                do { try await Task.sleep(for: .seconds(2)) } catch { cancelled.cancel() }
                return .init()
            }
            #expect(cancelled.isCancelled)
            #expect(result.tree.child(of: FileTree.rootID, named: "current") != nil)
            #expect(result.tree.child(of: FileTree.rootID, named: "previous") == nil)
        }
    }

    @Test("a parent-only refresh detects a replacement directory with the same name")
    func replacementDirectory() async throws {
        try await withTemporaryTree { fixture in
            let root = fixture.appendingPathComponent("root")
            let reports = root.appendingPathComponent("reports")
            let sibling = root.appendingPathComponent("sibling")
            try makeDirectory(reports)
            try makeDirectory(sibling)
            let oldFile = reports.appendingPathComponent("old.txt")
            let newFile = reports.appendingPathComponent("new.txt")
            let kept = sibling.appendingPathComponent("keep.txt")
            try writeFile(oldFile, bytes: 4096)
            try writeFile(kept, bytes: 8192)
            let initial = await scan(root)
            let cached = try #require(FileTree(serializedData: initial.serializedData()))
            let siblingID = try #require(cached.nodeID(forPath: sibling.path, rootPath: root.path))
            let siblingKey = try #require(cached.identity(of: siblingID))

            try fileManager.moveItem(at: reports, to: fixture.appendingPathComponent("previous"))
            try makeDirectory(reports)
            try writeFile(newFile, bytes: 32768)
            let (applied, updated) = try await applyChanges(changedDirectories: [root], to: cached, root: root)

            #expect(applied)
            let result = try #require(FileTree(serializedData: updated.serializedData()))
            let full = await scan(root)
            #expect(result.nodeID(forPath: oldFile.path, rootPath: root.path) == nil)
            #expect(result.nodeID(forPath: newFile.path, rootPath: root.path) != nil)
            #expect(result.nodeID(forPath: kept.path, rootPath: root.path) != nil)
            let keptID = try #require(result.nodeID(forPath: sibling.path, rootPath: root.path))
            #expect(result.identity(of: keptID) == siblingKey)
            #expect(total(result) == total(full))
        }
    }

    @Test("an event on the replacement itself refreshes its cached directory identity",
          arguments: [false, true])
    func directReplacementIdentity(subtree: Bool) async throws {
        try await withTemporaryTree { fixture in
            let root = fixture.appendingPathComponent("root")
            let folder = root.appendingPathComponent("reports")
            try makeDirectory(folder)
            try writeFile(folder.appendingPathComponent("old"), bytes: 4096)
            let initial = await scan(root)
            let oldID = try #require(initial.nodeID(forPath: folder.path, rootPath: root.path))
            let oldKey = try #require(initial.identity(of: oldID))
            try fileManager.moveItem(at: folder, to: fixture.appendingPathComponent("previous"))
            try makeDirectory(folder)
            let replacement = folder.appendingPathComponent("new")
            try writeFile(replacement, bytes: 8192)

            let result = try await applyChanges(changedDirectories: subtree ? [] : [folder],
                                                subtreesToRescan: subtree ? [folder] : [], to: initial, root: root)
            #expect(result.applied)
            let cached = try #require(FileTree(serializedData: result.tree.serializedData()))
            let id = try #require(cached.nodeID(forPath: folder.path, rootPath: root.path))
            let observed = try #require(VolumeAttributes.directoryIdentity(ofPath: folder.path))
            #expect(observed.key != oldKey)
            #expect(cached.identity(of: id) == observed.key)
            #expect(cached.nodeID(forPath: replacement.path, rootPath: root.path) != nil)
            #expect(cached.child(of: id, named: "old") == nil)
        }
    }

    @Test("a journal event for only a new or removed child reconciles its missing branch",
          arguments: [false, true])
    func childOnlyEvent(subtree: Bool) async throws {
        try await withTemporaryTree { root in
            let parent = root.appendingPathComponent("kept")
            try makeDirectory(parent)
            try writeFile(parent.appendingPathComponent("keep.txt"), bytes: 4096)
            let initial = await scan(root)
            let branch = parent.appendingPathComponent("new")
            let nested = branch.appendingPathComponent("nested")
            try makeDirectory(nested)
            let file = nested.appendingPathComponent("added.bin")
            try writeFile(file, bytes: 8192)
            let changed = subtree ? [] : [nested]
            let subtrees = subtree ? [nested] : []
            let added = try await applyChanges(changedDirectories: changed, subtreesToRescan: subtrees,
                                               to: initial, root: root)
            #expect(added.applied)
            #expect(added.tree.nodeID(forPath: file.path, rootPath: root.path) != nil)
            let full = await scan(root)
            #expect(total(added.tree) == total(full))
            try fileManager.removeItem(at: branch)
            let removed = try await applyChanges(changedDirectories: changed, subtreesToRescan: subtrees,
                                                 to: full, root: root)
            #expect(removed.applied)
            #expect(removed.tree.nodeID(forPath: branch.path, rootPath: root.path) == nil)
            #expect(total(removed.tree) == total(initial))
        }
    }

    @Test("a new directory holding a link to a known file matches a full scan")
    func newDirectoryWithKnownLink() async throws {
        try await withTemporaryTree { root in
            let original = root.appendingPathComponent("original.bin")
            try writeFile(original, bytes: 40_000)
            try fileManager.linkItem(at: original, to: root.appendingPathComponent("existing-link.bin"))

            let initial = await scan(root)
            let added = root.appendingPathComponent("added", isDirectory: true)
            try makeDirectory(added)
            try fileManager.linkItem(at: original, to: added.appendingPathComponent("new-link.bin"))

            let (applied, updated) = try await applyChanges(changedDirectories: [root], to: initial, root: root)

            #expect(applied)
            let rescanned = await scan(root)
            #expect(total(updated) == total(rescanned))
        }
    }

    @Test("Growth through one hard link updates the total when only its directory is refreshed")
    func changedHardLink() async throws {
        try await withTemporaryTree { root in
            let folder = root.appendingPathComponent("other")
            try makeDirectory(folder)
            let original = root.appendingPathComponent("original.bin")
            let link = folder.appendingPathComponent("link.bin")
            try writeFile(original, bytes: 4096)
            try fileManager.linkItem(at: original, to: link)
            let initial = await scan(root)
            try writeFile(link, bytes: 32768)
            let (applied, updated) = try await applyChanges(changedDirectories: [folder], to: initial, root: root)
            let full = await scan(root)
            #expect(applied)
            #expect(total(full) > total(initial))
            #expect(total(updated) == total(full))
            try fileManager.removeItem(at: link)
            let (_, remaining) = try await applyChanges(changedDirectories: [folder], to: updated, root: root)
            #expect(total(remaining) == total(full))
        }
    }

    @Test("growth and unlink in one batch remeasure the surviving small hard link")
    func changedThenUnlinked() async throws {
        try await withTemporaryTree { root in
            let folder = root.appendingPathComponent("other")
            try makeDirectory(folder)
            let original = root.appendingPathComponent("original.bin")
            let link = folder.appendingPathComponent("link.bin")
            try writeFile(original, bytes: 4096)
            try fileManager.linkItem(at: original, to: link)
            let initial = await scan(root)

            try writeFile(link, bytes: 32768)
            try fileManager.removeItem(at: link)
            let (applied, updated) = try await applyChanges(changedDirectories: [folder], to: initial, root: root)

            let full = await scan(root)
            #expect(applied)
            #expect(total(full) > total(initial))
            #expect(total(updated) == total(full))
        }
    }

    @Test("a rescanned subtree does not recount links held elsewhere")
    func rescannedSubtreeMatchesFullScan() async throws {
        try await withTemporaryTree { root in
            let deep = root.appendingPathComponent("deep/er", isDirectory: true)
            try makeDirectory(deep)
            let original = root.appendingPathComponent("original.bin")
            try writeFile(original, bytes: 40_000)
            try fileManager.linkItem(at: original, to: deep.appendingPathComponent("link.bin"))

            let initial = await scan(root)
            let (applied, updated) = try await applyChanges(
                subtreesToRescan: [root.appendingPathComponent("deep")], to: initial, root: root
            )

            #expect(applied)
            let rescanned = await scan(root)
            #expect(total(updated) == total(rescanned))
        }
    }

    @Test("deleting the link that carried the bytes keeps the file counted")
    func removingCountedLinkTransfersBytes() async throws {
        try await withTemporaryTree { root in
            let first = root.appendingPathComponent("first", isDirectory: true)
            let second = root.appendingPathComponent("second", isDirectory: true)
            try makeDirectory(first)
            try makeDirectory(second)
            let a = first.appendingPathComponent("data.bin")
            let b = second.appendingPathComponent("data.bin")
            try writeFile(a, bytes: 40_000)
            try fileManager.linkItem(at: a, to: b)

            let initial = await scan(root)
            let carrier = try #require([a, b].first { url in
                guard let id = initial.nodeID(forPath: url.path, rootPath: root.path) else { return false }
                return initial.size(of: id) > 0
            })
            try fileManager.removeItem(at: carrier)

            let (applied, updated) = try await applyChanges(
                changedDirectories: [carrier.deletingLastPathComponent()], to: initial, root: root
            )

            #expect(applied)
            let rescanned = await scan(root)
            #expect(total(updated) == total(rescanned))
            #expect(total(updated) >= 40_000)
        }
    }

    @Test("a large file that grows in place without a change event is re-measured")
    func largeFileGrowthWithoutEventIsCaught() async throws {
        try await withTemporaryTree { root in
            let disk = root.appendingPathComponent("vm.raw")
            try writeFile(disk, bytes: 70 << 20)
            let initial = await scan(root)

            let handle = try FileHandle(forWritingTo: disk)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: 0x5A, count: 30 << 20))
            try handle.close()

            let (applied, updated) = try await applyChanges(to: initial, root: root)
            #expect(applied)
            let rescanned = await scan(root)
            #expect(total(updated) == total(rescanned))
            #expect(total(updated) >= 100 << 20)
        }
    }

    @Test("a missing or replaced large file without an event requests a full traversal")
    func largeFileReplacement() async throws {
        try await withTemporaryTree { root in
            let disk = root.appendingPathComponent("vm.raw")
            try writeFile(disk, bytes: 64 << 20)
            let initial = await scan(root)
            let cached = try #require(FileTree(serializedData: initial.serializedData()))
            let unchanged = try await applyChanges(to: cached, root: root)
            #expect(unchanged.applied)
            try fileManager.moveItem(at: disk, to: root.appendingPathComponent("previous.raw"))
            let missing = try await applyChanges(to: cached, root: root)
            #expect(!missing.applied)

            try makeDirectory(disk)
            let directory = try await applyChanges(to: cached, root: root)
            #expect(!directory.applied)

            try fileManager.removeItem(at: disk)
            try writeFile(disk, bytes: 4096)
            let replaced = try await applyChanges(to: cached, root: root)
            #expect(!replaced.applied)
        }
    }

    @Test("an old single-link file that gains a link still falls back even with a capture time")
    func oldFileGainingLinkStillBails() async throws {
        try await withTemporaryTree { root in
            let sub = root.appendingPathComponent("sub", isDirectory: true)
            try makeDirectory(sub)
            let original = root.appendingPathComponent("original.bin")
            try writeFile(original, bytes: 40_000)
            try await Task.sleep(for: .milliseconds(20))
            let capturedAt = Date()

            let initial = await scan(root)
            try fileManager.linkItem(at: original, to: sub.appendingPathComponent("late-link.bin"))

            let (applied, _) = try await applyChanges(
                changedDirectories: [sub], to: initial, root: root, capturedAt: capturedAt
            )
            #expect(!applied)
        }
    }

    @Test("hard-linked files created after the capture are applied and counted once")
    func newHardLinkedFilesAreApplied() async throws {
        try await withTemporaryTree { root in
            let first = root.appendingPathComponent("first", isDirectory: true)
            let second = root.appendingPathComponent("second", isDirectory: true)
            try makeDirectory(first)
            try makeDirectory(second)
            let capturedAt = Date()
            let initial = await scan(root)
            try await Task.sleep(for: .milliseconds(20))

            let journal = first.appendingPathComponent("journal.bin")
            try writeFile(journal, bytes: 60_000)
            try fileManager.linkItem(at: journal, to: first.appendingPathComponent("journal-link.bin"))
            try fileManager.linkItem(at: journal, to: second.appendingPathComponent("journal-copy.bin"))

            let (applied, updated) = try await applyChanges(
                changedDirectories: [first, second], to: initial, root: root, capturedAt: capturedAt
            )
            #expect(applied)
            let rescanned = await scan(root)
            #expect(total(updated) == total(rescanned))
            #expect(total(updated) < 120_000)
        }
    }

    @Test("a hard link to a file that had one link at scan time falls back to a full scan")
    func unknownHardLinkRequestsFullScan() async throws {
        try await withTemporaryTree { root in
            let sub = root.appendingPathComponent("sub", isDirectory: true)
            try makeDirectory(sub)
            let original = root.appendingPathComponent("original.bin")
            try writeFile(original, bytes: 40_000)

            let initial = await scan(root)
            try fileManager.linkItem(at: original, to: sub.appendingPathComponent("late-link.bin"))

            let (applied, _) = try await applyChanges(changedDirectories: [sub], to: initial, root: root)

            #expect(!applied)
        }
    }

    @Test("hard-link records survive the cache round trip")
    func hardLinksSurviveSerialization() async throws {
        try await withTemporaryTree { root in
            let original = root.appendingPathComponent("original.bin")
            try writeFile(original, bytes: 40_000)
            try fileManager.linkItem(at: original, to: root.appendingPathComponent("link.bin"))

            let scanned = await scan(root)
            let cached = try #require(FileTree(serializedData: scanned.serializedData()))
            let (applied, updated) = try await applyChanges(changedDirectories: [root], to: cached, root: root)

            #expect(applied)
            let rescanned = await scan(root)
            #expect(total(updated) == total(rescanned))
        }
    }

    @Test("trees without complete file identities are rejected", arguments: [UInt32(0x444D_5434), 0x444D_5435])
    func previousFormatIsRejected(magic: UInt32) {
        var data = FileTree(rootName: "/").serializedData()
        withUnsafeBytes(of: magic) { data.replaceSubrange(0..<4, with: $0) }
        #expect(FileTree(serializedData: data) == nil)
    }
}
