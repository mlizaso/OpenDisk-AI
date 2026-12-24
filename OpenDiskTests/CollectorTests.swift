import Foundation
import Observation
import Testing
@testable import OpenDisk

@MainActor
@Suite("Collector", .serialized)
struct CollectorTests {
    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CollectorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeFile(_ name: String, in dir: URL, bytes: Int = 4) throws -> CollectedFile {
        let url = dir.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        return CollectedFile(path: url.path, name: name, size: Int64(bytes), isDirectory: false)
    }

    private func makeDir(_ name: String, in dir: URL, size: Int64 = 0) throws -> CollectedFile {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return CollectedFile(path: url.path, name: name, size: size, isDirectory: true)
    }

    @Test("collecting a folder swallows its already-collected children")
    func parentSwallowsChild() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try makeDir("dir", in: root, size: 10)
        let child = try makeFile("child.bin", in: dir.url, bytes: 4)

        let collector = Collector()
        collector.add(child)
        collector.add(dir)

        #expect(collector.count == 1)
        #expect(collector.contains(path: dir.path))
        #expect(!collector.contains(path: child.path))
        #expect(collector.totalBytes == 10)
    }

    @Test("adding a child under a collected folder is a no-op")
    func childUnderCollectedParentIgnored() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try makeDir("dir", in: root, size: 10)
        let child = try makeFile("child.bin", in: dir.url, bytes: 4)

        let collector = Collector()
        collector.add(dir)
        collector.add(child)

        #expect(collector.count == 1)
        #expect(collector.contains(path: dir.path))
        #expect(collector.totalBytes == 10)
        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)
    }

    @Test("duplicate adds are ignored and record no undo step")
    func duplicatesIgnored() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector()
        collector.add(file)
        collector.add(file)

        #expect(collector.count == 1)
        #expect(collector.totalBytes == 4)
        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)
    }

    @Test("totals track additions and removals")
    func totalsTrackChanges() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let b = try makeFile("b.bin", in: root, bytes: 8)

        let collector = Collector()
        #expect(collector.isEmpty)
        #expect(collector.totalBytes == 0)

        collector.add([a, b])
        #expect(collector.count == 2)
        #expect(collector.totalBytes == 12)

        collector.remove(a)
        #expect(collector.count == 1)
        #expect(collector.totalBytes == 8)
        #expect(!collector.contains(path: a.path))
        #expect(collector.contains(path: b.path))

        collector.clear()
        #expect(collector.isEmpty)
        #expect(collector.totalBytes == 0)
    }

    @Test("undo restores the collection one change at a time")
    func undoStepsBack() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let b = try makeFile("b.bin", in: root, bytes: 8)

        let collector = Collector()
        collector.add(a)
        collector.add(b)
        #expect(collector.count == 2)

        collector.undo()
        #expect(collector.count == 1)
        #expect(collector.contains(path: a.path))
        #expect(!collector.contains(path: b.path))

        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)

        collector.undo()
        #expect(collector.isEmpty)
    }

    @Test("a batch add undoes as a single step")
    func batchAddUndoesAtOnce() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let b = try makeFile("b.bin", in: root, bytes: 8)

        let collector = Collector()
        collector.add([a, b])
        #expect(collector.count == 2)
        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)
    }

    @Test("removals and clears can be undone")
    func removeAndClearUndo() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector()
        collector.add(a)
        collector.remove(a)
        #expect(collector.isEmpty)
        collector.undo()
        #expect(collector.contains(path: a.path))

        collector.clear()
        #expect(collector.isEmpty)
        collector.undo()
        #expect(collector.count == 1)
    }

    @Test("protected paths are refused and surface a notice")
    func protectedPathRefused() throws {
        let collector = Collector()
        collector.add(CollectedFile(path: "/System", name: "System", size: 1, isDirectory: true))

        #expect(collector.isEmpty)
        #expect(collector.blockedNotice?.contains("System") == true)
        #expect(!collector.canUndo)
    }

    @Test("synthetic and nonexistent paths are refused silently")
    func syntheticAndMissingRefused() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("never-created.bin")

        let collector = Collector()
        collector.add(CollectedFile(path: "::synthetic", name: "synthetic", size: 1, isDirectory: false))
        collector.add(CollectedFile(path: missing.path, name: "never-created.bin", size: 1, isDirectory: false))

        #expect(collector.isEmpty)
        #expect(collector.blockedNotice == nil)
        #expect(!collector.canUndo)
    }

    @Test("contains(path:) matches exactly the collected paths")
    func containsPath() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector()
        #expect(!collector.contains(path: a.path))
        collector.add(a)
        #expect(collector.contains(path: a.path))
        #expect(!collector.contains(path: root.path))
    }

    @Test("deleteAll removes temp files, reports totals, and clears undo")
    func deleteAllRemovesTempFiles() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let dir = try makeDir("dir", in: root, size: 8)
        _ = try makeFile("inner.bin", in: dir.url, bytes: 8)

        let collector = Collector()
        collector.add([a, dir])
        #expect(collector.count == 2)

        let result = await collector.deleteAll()

        #expect(result.deletedCount == 2)
        #expect(result.failures.isEmpty)
        #expect(collector.deletionResult?.id == result.id)
        #expect(result.estimatedBytes == 12)
        #expect(result.volumes.count == 1)
        #expect(result.volumes.first?.before != nil)
        #expect(result.volumes.first?.after != nil)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(collector.isEmpty)
        #expect(collector.deletionProgress == nil)
        #expect(!collector.canUndo)
    }

    @Test("deleteAll removes missing items from the queue and reports the failure")
    func deleteAllReportsFailures() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let doomed = try makeFile("gone.bin", in: root, bytes: 8)

        let collector = Collector()
        collector.add([a, doomed])
        try FileManager.default.removeItem(at: doomed.url)

        let result = await collector.deleteAll()

        #expect(result.deletedCount == 1)
        #expect(result.failures.count == 1)
        #expect(collector.deletionResult?.id == result.id)
        #expect(result.failures.first?.path == doomed.path)
        #expect(result.estimatedBytes == 4)
        #expect(collector.isEmpty)
        #expect(result.failures.first?.needsReview == true)
        #expect(!collector.contains(path: doomed.path))
        #expect(!collector.contains(path: a.path))
    }

    @Test("dropping a dragged-out item where nothing accepts it removes it from the collector")
    func dragOutToNowhereRemoves() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.txt", in: root)
        let b = try makeFile("b.txt", in: root)
        let collector = Collector()
        collector.add([a, b])

        collector.beginDragOut([a])
        collector.endDragOut(operation: [])

        #expect(collector.items == [b])
        #expect(collector.draggingOut == nil)
        #expect(FileManager.default.fileExists(atPath: a.path))
        collector.undo()
        #expect(collector.items == [a, b])
    }

    @Test("dropping back on the collector keeps the item, elsewhere in the window removes it")
    func dragOutRespectsKeepZones() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.txt", in: root)
        let b = try makeFile("b.txt", in: root)
        let collector = Collector()
        collector.add([a, b])
        collector.keepZones["footer"] = CGRect(x: 0, y: 400, width: 400, height: 60)

        collector.beginDragOut([a])
        collector.endDragOut(operation: .copy)
        collector.resolveDragOut(droppedAt: CGPoint(x: 100, y: 420))
        #expect(collector.items == [a, b])
        #expect(collector.draggingOut == nil)

        collector.beginDragOut([a])
        collector.resolveDragOut(droppedAt: CGPoint(x: 100, y: 100))
        collector.endDragOut(operation: .copy)
        #expect(collector.items == [b])
    }

    @Test("dragging out everything clears the collector and the files stay on disk")
    func dragOutAll() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try ["a", "b", "c"].map { try makeFile("\($0).txt", in: root) }
        let collector = Collector()
        collector.add(files)

        collector.beginDragOut(collector.items)
        collector.endDragOut(operation: [])

        #expect(collector.isEmpty)
        let allExist = files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        #expect(allExist)
    }

    @Test("a replacement directory is never deleted in place of a collected file")
    func changedAfterCollection() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFile("target", in: root)
        let collector = Collector()
        collector.add(target)
        try FileManager.default.removeItem(at: target.url)
        let replacement = try makeDir("target", in: root)
        let child = try makeFile("keep", in: replacement.url)
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 0)
        #expect(result.failures.count == 1)
        #expect(collector.deletionResult?.failures.first?.path == target.path)
        #expect(collector.deletionResult?.failures.first?.error.isEmpty == false)
        #expect(FileManager.default.fileExists(atPath: child.path))
    }

    @Test("bulk cache cleanup excludes archives, credentials and Trash")
    func cacheRoots() {
        let paths = Set(CleanableCacheCatalog.locations.map(\.path))
        for suffix in ["/.Trash", "/Library/Developer/Xcode/Archives", "/.cache/huggingface"] {
            #expect(!paths.contains(UserHome.path + suffix))
        }
    }

    @Test("Nested additions before the background walk cannot be folded into the reviewed folder")
    func immediateNestedAddition() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("queue", in: root)
        let subfolder = try makeDir("nested", in: folder.url)
        let collector = Collector()
        collector.add(folder)
        let added = try makeFile("new", in: subfolder.url)
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 0)
        #expect(result.failures.first?.needsReview == true)
        #expect(FileManager.default.fileExists(atPath: added.path))
    }

    @Test("A non-atomic same-size edit invalidates a folder even after undo and restoring mtime")
    func editedDescendant() async throws {
        let fm = FileManager.default
        let root = try makeTempRoot()
        defer { try? fm.removeItem(at: root) }
        let folder = try makeDir("queue", in: root)
        let subfolder = try makeDir(".hidden", in: folder.url)
        let file = try makeFile("work.txt", in: subfolder.url)
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        let collector = Collector()
        collector.add(folder)
        #expect(await collector.incompleteFolders(in: [folder]).isEmpty)
        collector.remove(folder)
        try Data(repeating: 1, count: 4).write(to: file.url)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        collector.undo()
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 0 && result.estimatedBytes == 0)
        #expect(result.failures.first?.needsReview == true)
        #expect(fm.fileExists(atPath: file.path))
    }

    @Test("An unreadable nested branch invalidates the initial check and cannot authorize a later deletion")
    func incompleteFolder() async throws {
        let fm = FileManager.default
        let root = try makeTempRoot()
        defer { try? fm.removeItem(at: root) }
        let folder = try makeDir("queue", in: root)
        let nested = try makeDir("locked", in: folder.url)
        let file = try makeFile("keep", in: nested.url)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: nested.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nested.path) }
        let collector = Collector()
        collector.add(folder)
        #expect(await collector.incompleteFolders(in: [folder]) == [folder.path])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nested.path)
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 0 && result.failures.first?.needsReview == true)
        #expect(fm.fileExists(atPath: file.path))

        collector.add(folder)
        #expect(await collector.incompleteFolders(in: [folder]).isEmpty)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: nested.path)
        let denied = await collector.deleteAll()
        #expect(denied.deletedCount == 0 && denied.failures.first?.needsReview == true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nested.path)
        #expect(fm.fileExists(atPath: file.path))
    }

    @Test("A changed descendant blocks just that folder, and links to other trees are never followed")
    func nestedAdditionAfterCheck() async throws {
        let fm = FileManager.default
        let root = try makeTempRoot()
        defer { try? fm.removeItem(at: root) }
        let folder = try makeDir("queue", in: root)
        let nested = try makeDir("nested", in: folder.url)
        let stable = try makeDir("stable", in: root)
        try fm.createSymbolicLink(at: stable.url.appendingPathComponent("link"), withDestinationURL: nested.url)
        let collector = Collector()
        collector.add([folder, stable])
        #expect(await collector.incompleteFolders(in: collector.items).isEmpty)
        let file = try makeFile("late.txt", in: nested.url)
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 1)
        #expect(result.failures.map(\.path) == [folder.path])
        #expect(fm.fileExists(atPath: file.path))
        #expect(!fm.fileExists(atPath: stable.path))
    }

    @Test("model and large downloads require opt-in, including parent folders")
    func downloadReview() {
        let candidates = CleanableCacheCatalog.locations.map { location in
            CollectedFile(path: location.path, name: location.name, size: 100, isDirectory: true)
        }
        let selected = CleanableCacheCatalog.defaultSelection(in: candidates)
        #expect(selected.contains(UserHome.path + "/Library/Caches/pip"))
        for suffix in ["/.cache/huggingface/hub", "/.cache/torch/hub/checkpoints",
                       "/.cache/ms-playwright", "/.cache/puppeteer"] {
            #expect(!selected.contains(UserHome.path + suffix))
        }
        let parent = CollectedFile(path: UserHome.path + "/.cache", name: ".cache", size: 400, isDirectory: true)
        #expect(CleanableCacheCatalog.defaultSelection(in: [parent]).isEmpty)
    }

    @Test("only checked files are removed and measured free space can fall despite a deletion")
    func observedDeltaAndSelection() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFile("selected", in: root, bytes: 10)
        let other = try makeFile("unchecked", in: root, bytes: 8)
        let collector = Collector { _ in FileManager.default.fileExists(atPath: target.path) ? 1_000 : 950 }
        collector.add([target, other])
        let empty = await collector.deleteAll(includedPaths: [])
        #expect(empty.deletedCount == 0)
        #expect(collector.count == 2)
        #expect(collector.canUndo)
        let result = await collector.deleteAll(includedPaths: [target.path])
        #expect(result.deletedCount == 1)
        #expect(result.estimatedBytes == 10)
        #expect(result.volumes.count == 1)
        #expect(result.volumes.first?.before == 1_000)
        #expect(result.volumes.first?.after == 950)
        #expect(result.volumes.first?.delta == -50)
        #expect(collector.items == [other])
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test("Manually collected model stores, parents and files require opt-in without expanding bulk cleanup")
    func manualModelReview() {
        func item(_ path: String, directory: Bool = true) -> CollectedFile {
            CollectedFile(path: path, name: "item", size: 10, isDirectory: directory)
        }
        for rule in AIRule.homeRules where rule.kind == .models {
            for base in [UserHome.path, "/System/Volumes/Data" + UserHome.path, "/Volumes/External"] {
                let root = base + "/" + rule.relativePath
                let parent = (root as NSString).deletingLastPathComponent
                let files = [item(root), item(parent), item(parent + "/"), item(root + "/weights.bin", directory: false)]
                #expect(files.allSatisfy { CleanableCacheCatalog.kind(for: $0) == .model })
                #expect(CleanableCacheCatalog.defaultSelection(in: files).isEmpty)
            }
        }
        let others = [item("/Volumes/External/.ollama/models-old"), item("/Volumes/External/.ollama/logs"),
                      item("/Volumes/External/other.lmstudio/models")]
        #expect(CleanableCacheCatalog.defaultSelection(in: others) == Set(others.map(\.path)))
        #expect(!CleanableCacheCatalog.locations.contains { $0.path.hasSuffix("/.ollama/models") })
    }

    @Test("two hard-link names share an estimate and deleting both revalidates the second name")
    func hardLinkNames() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeFile("first", in: root, bytes: 12)
        let second = CollectedFile(path: root.appendingPathComponent("second").path,
                                   name: "second", size: first.size, isDirectory: false)
        try FileManager.default.linkItem(at: first.url, to: second.url)
        let collector = Collector { _ in nil }
        collector.add(first)
        #expect(collector.totalBytes == 0)
        collector.add(second)
        #expect(collector.totalBytes == 12)
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 2)
        #expect(result.estimatedBytes == 12)
        #expect(result.failures.isEmpty)
        #expect(result.volumes.count == 1)
        #expect(result.volumes.first?.delta == nil)
        #expect(!FileManager.default.fileExists(atPath: second.path))
    }

    @Test("one removed hard link earns no estimate and a later change blocks retry")
    func changedRemainingLink() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeFile("first", in: root)
        let second = CollectedFile(path: root.appendingPathComponent("second").path,
                                   name: "second", size: first.size, isDirectory: false)
        try FileManager.default.linkItem(at: first.url, to: second.url)
        let collector = Collector()
        collector.add([first, second])
        let result = await collector.deleteAll(includedPaths: [first.path])
        #expect(result.deletedCount == 1)
        #expect(result.estimatedBytes == 0)
        #expect(collector.items == [second])
        try Data(count: 8).write(to: second.url)
        let retry = await collector.deleteAll()
        #expect(retry.deletedCount == 0)
        #expect(retry.failures.first?.needsReview == true)
        #expect(collector.isEmpty)
        #expect(FileManager.default.fileExists(atPath: second.path))
        let fresh = CollectedFile(path: second.path, name: second.name, size: 8, isDirectory: false)
        collector.add(fresh)
        #expect(collector.items == [fresh])
    }

    @Test("files collected during deletion stay queued and are not deleted")
    func additionsDuringDeletionArePreserved() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFile("target.bin", in: root, bytes: 4)
        let added = try makeFile("added.bin", in: root, bytes: 8)

        let collector = Collector()
        collector.add(target)
        // Add after deleteAll captures its targets, when progress is first
        // published. Observation makes the interleaving deterministic.
        withObservationTracking {
            _ = collector.deletionProgress
        } onChange: {
            MainActor.assumeIsolated { collector.add(added) }
        }

        let result = await collector.deleteAll()

        #expect(result.deletedCount == 1)
        #expect(result.estimatedBytes == 4)
        #expect(result.failures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(FileManager.default.fileExists(atPath: added.path))
        #expect(collector.items == [added])
        #expect(collector.totalBytes == 8)
        #expect(collector.deletionProgress == nil)
    }
}
