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

    private func allocation(of file: CollectedFile) throws -> Int64 {
        var info = stat()
        let status = lstat(file.path, &info)
        try #require(status == 0)
        return info.st_blocks * 512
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

    @Test("a large drop with a late parent collapses only its descendants and preserves undo")
    func lateParentInBatch() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = try makeDir("folder", in: root)
        let sibling = try makeDir("folder-old", in: root)
        let children = try (0..<64).map { try makeDir("part-\($0)", in: parent.url) }
        let other = try makeFile("other", in: root)
        let collector = Collector()
        collector.add([children[0], sibling])
        collector.add(children + [other, parent, other, children[1]])
        #expect(collector.items == [sibling, other, parent])
        #expect(!collector.contains(path: children[0].path))
        #expect(await collector.incompleteFolders(in: collector.items).isEmpty)
        collector.undo()
        #expect(collector.items == [children[0], sibling])
        #expect(!collector.contains(path: parent.path))
        #expect(await collector.incompleteFolders(in: collector.items).isEmpty)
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
        let system = CollectedFile(path: "/System", name: "System", size: 1, isDirectory: true)
        #expect(!collector.add(system))

        #expect(collector.isEmpty)
        #expect(collector.blockedNotice?.contains("System") == true)
        #expect(!collector.canUndo)

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let allowed = try makeFile("allowed", in: root)
        let mixed = Collector()
        #expect(mixed.add([system, allowed]))
        #expect(mixed.items == [allowed])
        #expect(mixed.blockedNotice?.contains("System") == true)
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

    @Test("stale tracked files are refused without blocking unchanged hard links or unrelated files")
    func staleTrackedFiles() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try makeFile("record", in: root, bytes: 4096)
        let link = root.appendingPathComponent("copy")
        try FileManager.default.linkItem(at: original.url, to: link)
        var info = stat()
        try #require(lstat(original.path, &info) == 0)
        let key = FileTree.HardLinkKey(device: info.st_dev, fileID: info.st_ino)
        let scanned = CollectedFile(path: original.path, name: original.name, size: info.st_blocks * 512,
                                    isDirectory: false, scanIdentity: key)
        let alias = CollectedFile(path: link.path, name: "copy", size: 0, isDirectory: false, scanIdentity: key)
        let payload = try JSONEncoder().encode(scanned)
        #expect(try JSONDecoder().decode(CollectedFile.self, from: payload).scanIdentity == nil)
        let collector = Collector()
        #expect(collector.add([scanned, alias]))
        #expect(collector.totalBytes == info.st_blocks * 512)
        collector.undo()

        try FileManager.default.moveItem(at: original.url, to: root.appendingPathComponent("previous"))
        let replacement = try makeFile("record", in: root, bytes: 4096)
        let other = try makeFile("other", in: root)
        #expect(!collector.add(scanned))
        #expect(collector.isEmpty && !collector.canUndo)
        #expect(collector.add([scanned, other]))
        #expect(collector.items == [other])
        #expect(FileManager.default.fileExists(atPath: replacement.path))
    }

    @Test("a small file that outgrows its scan allocation needs a fresh row before collection")
    func staleUntrackedFileSize() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeFile("small", in: root, bytes: 4096)
        let scanned = CollectedFile(path: file.path, name: file.name, size: try allocation(of: file),
                                    isDirectory: false)
        let collector = Collector()
        #expect(collector.add(scanned))
        collector.undo()
        try Data(repeating: 1, count: 131_073).write(to: file.url)
        #expect(!collector.add(scanned))
        #expect(collector.isEmpty && !collector.canUndo)
        #expect(collector.blockedNotice?.contains("Rescan") == true)

        let fresh = CollectedFile(path: file.path, name: file.name, size: try allocation(of: file),
                                  isDirectory: false)
        #expect(collector.add(fresh))
        #expect(collector.totalBytes == fresh.size)
    }

    @Test("folder review replaces a preview or partial size with the measured allocation", arguments: [false, true])
    func partialFolderSize(tracked: Bool) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("in-progress", in: root)
        let file = try makeFile("data", in: folder.url, bytes: 8192)
        let bytes = try allocation(of: file)
        let key = try #require(VolumeAttributes.directoryIdentity(ofPath: folder.path))
        let partial = CollectedFile(path: folder.path, name: folder.name, size: tracked ? 4096 : 0,
                                    isDirectory: true, scanIdentity: tracked ? key.key : nil)
        let collector = Collector()
        #expect(collector.add(partial))
        let review = await collector.folderReview(in: [partial])
        #expect(review.unavailable.isEmpty)
        #expect(collector.totalBytes == bytes)
        #expect(collector.formattedSize(for: partial) == ByteFormatter.formatFileSize(bytes))
        let unchecked = await collector.deleteAll(includedPaths: [])
        #expect(unchecked.deletedCount == 0 && collector.items == [partial])
        #expect(FileManager.default.fileExists(atPath: file.path))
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

    @Test("a new nested file after the last walk survives permanent folder removal")
    func lateFolderAddition() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("queue", in: root)
        let nested = try makeDir("nested", in: folder.url)
        let added = nested.url.appendingPathComponent("late")
        let collector = Collector()
        collector.add(folder)
        let result = await collector.deleteAll { _ in
            try Data([1, 2]).write(to: added)
        }
        #expect(result.deletedCount == 0 && result.estimatedBytes == 0)
        #expect(result.failures.first?.needsReview == true)
        #expect(try Data(contentsOf: added) == Data([1, 2]))
    }

    @Test("a file replaced with a folder after the last check is never removed recursively")
    func lateFileReplacement() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try makeFile("target", in: root)
        let added = item.url.appendingPathComponent("keep")
        let collector = Collector()
        collector.add(item)
        let result = await collector.deleteAll { _ in
            try FileManager.default.removeItem(at: item.url)
            try FileManager.default.createDirectory(at: item.url, withIntermediateDirectories: false)
            try Data([3]).write(to: added)
        }
        #expect(result.deletedCount == 0 && result.failures.first?.needsReview == true)
        #expect(try Data(contentsOf: added) == Data([3]))
    }

    @Test("a late edit stops folder deletion and reports any earlier removals")
    func changedDuringFolderRemoval() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("queue", in: root)
        let first = try makeFile("a", in: folder.url)
        let edited = try makeFile("b", in: folder.url)
        let collector = Collector()
        collector.add(folder)
        let result = await collector.deleteAll { path in
            if path.hasSuffix("/b") { try Data([4]).write(to: edited.url) }
        }
        #expect(result.deletedCount == 0 && result.estimatedBytes == 0)
        #expect(result.failures.first?.needsReview == true)
        #expect(result.failures.first?.error.contains("already deleted") == true)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(try Data(contentsOf: edited.url) == Data([4]))
    }

    @Test("a reviewed folder with nested hard links can be removed without affecting outside names")
    func nestedHardLinks() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("queue", in: root)
        let nested = try makeDir("nested", in: folder.url)
        let first = try makeFile("a", in: folder.url)
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.linkItem(at: first.url, to: nested.url.appendingPathComponent("b"))
        try FileManager.default.linkItem(at: first.url, to: outside)
        let collector = Collector()
        collector.add(folder)
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 1 && result.failures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try Data(contentsOf: outside) == Data(count: 4))
    }

    @Test("Hard links across two selected folders and a file follow this batch's own changes only")
    func linksAcrossFolders() async throws {
        let root = try makeTempRoot()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let first = try makeDir("first", in: root, size: 4_096)
        let second = try makeDir("second", in: root)
        let file = try makeFile("regular", in: root)
        let outside = root.appendingPathComponent("retained")
        for url in [first.url.appendingPathComponent("a"), second.url.appendingPathComponent("b"), outside] {
            try fm.linkItem(at: file.url, to: url)
        }
        let collector = Collector()
        collector.add([first, file, second])
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 3 && result.failures.isEmpty)
        #expect(result.estimatedBytes == 0)
        #expect(collector.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: root.path) == ["retained"])
        #expect(try Data(contentsOf: outside) == Data(count: 4))
    }

    @Test("an unchecked folder keeps its verified link baseline and gains the final allocation")
    func uncheckedLinkedFolder() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeDir("first", in: root, size: 12_288)
        let other = try makeDir("other", in: root)
        let shared = try makeFile("shared", in: first.url, bytes: 8_192)
        let exclusive = try makeFile("exclusive", in: first.url, bytes: 4_096)
        try FileManager.default.linkItem(at: shared.url, to: other.url.appendingPathComponent("copy"))
        let sharedBytes = try allocation(of: shared)
        let exclusiveBytes = try allocation(of: exclusive)
        let collector = Collector()
        collector.add([first, other])
        #expect(await collector.incompleteFolders(in: collector.items).isEmpty)
        #expect(collector.estimatedBytes(for: [first]) == exclusiveBytes)
        #expect(collector.estimatedBytes(for: [other]) == 0)
        #expect(collector.totalBytes == exclusiveBytes + sharedBytes)
        let result = await collector.deleteAll(includedPaths: [first.path])
        #expect(result.deletedCount == 1 && result.estimatedBytes == exclusiveBytes)
        #expect(collector.items == [other] && collector.totalBytes == sharedBytes)
        #expect(collector.formattedSize(for: other) == ByteFormatter.formatFileSize(sharedBytes))
        collector.clear()
        collector.undo()
        #expect(collector.formattedSize(for: other) == ByteFormatter.formatFileSize(sharedBytes))
        let retry = await collector.deleteAll()
        #expect(retry.deletedCount == 1 && retry.failures.isEmpty)
        #expect(retry.estimatedBytes == sharedBytes)
    }

    @Test("mixed folder and standalone links use the checked allocation in either order", arguments: [false, true])
    func mixedLinkAllocation(folderFirst: Bool) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for truncate in [false, true] {
            let folder = try makeDir("folder-\(truncate)", in: root)
            let file = try makeFile("standalone-\(truncate)", in: root)
            try FileManager.default.linkItem(at: file.url, to: folder.url.appendingPathComponent("copy"))
            if truncate {
                // The row still carries its old size when the file changes before collection.
                let handle = try FileHandle(forWritingTo: file.url)
                try handle.truncate(atOffset: 0)
                try handle.close()
            }
            let bytes = try allocation(of: file)
            let collector = Collector()
            collector.add(folderFirst ? [folder, file] : [file, folder])
            #expect(await collector.incompleteFolders(in: [folder]).isEmpty)
            #expect(collector.estimatedBytes(for: [file]) == 0 && collector.estimatedBytes(for: [folder]) == 0)
            #expect(collector.totalBytes == bytes)
            let result = await collector.deleteAll()
            #expect(result.deletedCount == 2 && result.failures.isEmpty)
            #expect(result.estimatedBytes == bytes)
        }
    }

    @Test("The surviving hard-link row shows its allocation whichever name was credited by the scan",
          arguments: [false, true])
    func retainedLinkSize(removeCredited: Bool) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let credited = try makeFile("original", in: root, bytes: 8_192)
        let alias = CollectedFile(path: root.appendingPathComponent("weights.gguf").path,
                                  name: "weights.gguf", size: 0, isDirectory: false)
        try FileManager.default.linkItem(at: credited.url, to: alias.url)
        let bytes = try allocation(of: credited)
        let collector = Collector()
        collector.add([credited, alias])
        let removed = removeCredited ? credited : alias
        let retained = removeCredited ? alias : credited
        let result = await collector.deleteAll(includedPaths: [removed.path])
        #expect(result.deletedCount == 1 && result.estimatedBytes == 0)
        #expect(collector.items == [retained])
        #expect(collector.totalBytes == (removeCredited ? bytes : credited.size))
        #expect(collector.formattedSize(for: retained) == collector.formattedTotal)
    }

    @Test("a zero-size alias and a stale standalone size cannot credit a truncated file")
    func staleStandaloneLinks() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeFile("current", in: root, bytes: 0)
        let stale = CollectedFile(path: current.path, name: current.name, size: 65_536, isDirectory: false)
        let alias = CollectedFile(path: root.appendingPathComponent("other").path,
                                  name: "other", size: 0, isDirectory: false)
        try FileManager.default.linkItem(at: current.url, to: alias.url)
        let bytes = try allocation(of: current)
        let collector = Collector()
        collector.add([stale, alias])
        #expect(collector.totalBytes == bytes)
        let result = await collector.deleteAll()
        #expect(result.deletedCount == 2 && result.estimatedBytes == bytes)
    }

    @Test("a retained folder keeps its original fingerprint through two completed unlink batches")
    func twiceRetainedFolder() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeDir("first", in: root)
        let second = try makeDir("second", in: root)
        let third = try makeDir("third", in: root)
        let shared = try makeFile("shared", in: first.url)
        let bytes = try allocation(of: shared)
        for folder in [second, third] {
            try FileManager.default.linkItem(at: shared.url, to: folder.url.appendingPathComponent("copy"))
        }
        let collector = Collector()
        collector.add([first, second, third])
        for folder in [first, second] {
            let result = await collector.deleteAll(includedPaths: [folder.path])
            #expect(result.deletedCount == 1 && result.failures.isEmpty && result.estimatedBytes == 0)
            #expect(collector.totalBytes == bytes)
        }
        #expect(collector.items == [third])
        let last = await collector.deleteAll()
        #expect(last.deletedCount == 1 && last.failures.isEmpty && last.estimatedBytes == bytes)
    }

    @Test("a partly deleted folder cannot authorize cleanup of a surviving hard link")
    func partialLinkedFolder() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeDir("first", in: root)
        let other = try makeDir("other", in: root)
        let shared = try makeFile("a", in: first.url)
        let edited = try makeFile("b", in: first.url)
        let remaining = other.url.appendingPathComponent("copy")
        try FileManager.default.linkItem(at: shared.url, to: remaining)
        let collector = Collector()
        collector.add([first, other])
        let result = await collector.deleteAll(includedPaths: [first.path]) { path in
            if path.hasSuffix("/b") { try Data([7]).write(to: edited.url) }
        }
        #expect(result.deletedCount == 0 && result.estimatedBytes == 0)
        let failure = try #require(result.failures.first)
        #expect(failure.needsReview && failure.error.contains("already deleted") && failure.error.contains("hard links"))
        #expect(!FileManager.default.fileExists(atPath: shared.path))
        #expect(try Data(contentsOf: edited.url) == Data([7]))
        #expect(collector.items == [other] && !collector.canUndo)
        let retry = await collector.deleteAll()
        #expect(retry.deletedCount == 0 && retry.failures.first?.needsReview == true)
        #expect(try Data(contentsOf: remaining) == Data(count: 4))
        #expect(collector.isEmpty)
    }

    @Test("stopping preserves linked folders through a second batch and a zero-size scan alias")
    func stoppedLinkedFolders() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeDir("first", in: root, size: 4_096)
        let second = try makeDir("second", in: root)
        let third = try makeDir("third", in: root)
        let shared = try makeFile("shared", in: first.url, bytes: 4_096)
        let bytes = try allocation(of: shared)
        let alias = CollectedFile(path: root.appendingPathComponent("alias").path,
                                  name: "alias", size: 0, isDirectory: false)
        for url in [second.url.appendingPathComponent("a"), third.url.appendingPathComponent("b"), alias.url] {
            try FileManager.default.linkItem(at: shared.url, to: url)
        }
        let collector = Collector()
        collector.add([first, second, third, alias])
        let stopped = await collector.deleteAll { path in
            if path.hasSuffix("/first") {
                DispatchQueue.main.sync { collector.stopAfterCurrentItem() }
            }
        }
        #expect(stopped.deletedCount == 1 && stopped.skippedCount == 3 && stopped.estimatedBytes == 0)
        #expect(collector.items == [second, third, alias] && collector.totalBytes == bytes)
        let resumed = await collector.deleteAll(includedPaths: [second.path, third.path])
        #expect(resumed.deletedCount == 2 && resumed.failures.isEmpty && resumed.estimatedBytes == 0)
        #expect(collector.items == [alias] && collector.totalBytes == bytes)
        #expect(collector.formattedSize(for: alias) == ByteFormatter.formatFileSize(bytes))
        let last = await collector.deleteAll()
        #expect(last.deletedCount == 1 && last.estimatedBytes == bytes)
    }

    @Test("a pending unchecked folder accepts only the prior unlink, never a later edit", arguments: [false, true])
    func pendingLinkedFolder(edited: Bool) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeFile("first", in: root)
        let folder = try makeDir("folder", in: root)
        let remaining = folder.url.appendingPathComponent("remaining")
        try FileManager.default.linkItem(at: first.url, to: remaining)
        let collector = Collector()
        collector.add([first, folder])
        let initial = await collector.deleteAll(includedPaths: [first.path])
        #expect(initial.deletedCount == 1 && initial.estimatedBytes == 0)
        if edited { try Data([4, 3, 2, 1]).write(to: remaining) }
        let retry = await collector.deleteAll()
        if edited {
            #expect(retry.deletedCount == 0 && retry.failures.first?.needsReview == true)
            #expect(try Data(contentsOf: remaining) == Data([4, 3, 2, 1]))
        } else {
            #expect(retry.deletedCount == 1 && retry.failures.isEmpty)
        }
    }

    @Test("An independent write after unlinking a sibling is not accepted as a batch link change")
    func changedLinkAcrossFolders() async throws {
        let root = try makeTempRoot()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let first = try makeDir("first", in: root)
        let second = try makeDir("second", in: root)
        let source = try makeFile("shared", in: first.url)
        let retained = second.url.appendingPathComponent("keep")
        try fm.linkItem(at: source.url, to: retained)
        let collector = Collector()
        collector.add([first, second])
        let result = await collector.deleteAll { path in
            if path.hasSuffix("/first") { try Data([8, 7, 6, 5]).write(to: retained) }
        }
        #expect(result.deletedCount == 1)
        #expect(result.failures.first?.path == second.path)
        #expect(result.failures.first?.needsReview == true)
        #expect(try Data(contentsOf: retained) == Data([8, 7, 6, 5]))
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

    @Test("download aliases, contents and parent folders require opt-in, but similarly named siblings do not")
    func downloadAliases() {
        for location in CleanableCacheCatalog.locations where location.kind == .download {
            let path = location.path.uppercased()
            let parent = (location.path as NSString).deletingLastPathComponent + "/"
            let aliases = [path, "/SYSTEM/VOLUMES/DATA" + location.path, parent].map {
                CollectedFile(path: $0, name: location.name, size: 8, isDirectory: true)
            }
            let child = CollectedFile(path: path + "/image", name: "image", size: 4, isDirectory: false)
            let sibling = CollectedFile(path: location.path + "-old", name: "old", size: 8, isDirectory: true)
            #expect(CleanableCacheCatalog.defaultSelection(in: aliases + [child, sibling]) == [sibling.path])
        }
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

    @Test("Loose model files require opt-in by filename even with no credited bytes")
    func standaloneModelReview() {
        func item(_ name: String, folder: Bool = false) -> CollectedFile {
            CollectedFile(path: "/Volumes/External/" + name, name: "display", size: 0, isDirectory: folder)
        }
        let models = [item("custom.GgUf"), item("trained.SafeTensors")]
        let others = [item("custom.gguf.txt"), item("trained.safetensors-old"), item("data.gguf", folder: true)]
        #expect(models.allSatisfy { CleanableCacheCatalog.kind(for: $0) == .possibleModel })
        #expect(CleanableCacheCatalog.defaultSelection(in: models + others) == Set(others.map(\.path)))
    }

    @Test("A Library cache folder requires opt-in only when a llama.cpp store is present")
    func libraryModelCache() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let caches = try makeDir("Library/Caches", in: root)
        let store = try makeDir("llama.cpp", in: caches.url)
        let data = try makeFile("download", in: store.url)
        let other = try makeDir("llama.cpp-old", in: caches.url)
        #expect(CleanableCacheCatalog.kind(for: caches) == nil)
        #expect(CleanableCacheCatalog.defaultSelection(in: [store, data, other]) == [other.path])
        let collector = Collector()
        #expect(collector.add([caches]))
        let review = await collector.folderReview(in: collector.items)
        #expect(review.modelFolders == [caches.path] && review.selected.isEmpty)
    }

    @Test("Data stores and enclosing folders require explicit selection",
          arguments: ["huggingface/datasets", "huggingface/xet", "huggingface/assets", "modelscope/hub/datasets"])
    func dataDownloadReview(storeName: String) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backup = try makeDir("backup", in: root)
        let store = try makeDir(".cache/\(storeName)", in: backup.url)
        let data = try makeFile("chunk", in: store.url)
        let similar = try makeDir(".cache/\(storeName)-old", in: root)
        let kept = try makeFile("keep", in: similar.url)
        #expect(CleanableCacheCatalog.kind(for: store) == .download)
        #expect(CleanableCacheCatalog.defaultSelection(in: [store, data, similar]) == [similar.path])
        #expect(!CleanableCacheCatalog.locations.contains { $0.path.hasSuffix("/.cache/\(storeName)") })

        let collector = Collector()
        #expect(collector.add([store, backup, similar]))
        let review = await collector.folderReview(in: collector.items)
        #expect(review.downloadFolders == [backup.path])
        #expect(review.modelFolders.isEmpty && review.unavailable.isEmpty)
        #expect(review.selected == [similar.path])
        #expect(FileManager.default.fileExists(atPath: data.path))
        let result = await collector.deleteAll(includedPaths: [backup.path])
        #expect(result.deletedCount == 1 && result.failures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: data.path))
        #expect(FileManager.default.fileExists(atPath: kept.path))
    }

    @Test("A collapsed parent with a nested model stays unchecked and can still be selected explicitly")
    func standaloneModelFolderReview() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = try makeDir("project", in: root)
        let nested = try makeDir(".hidden", in: parent.url)
        let model = try makeFile("weights.SAFETENSORS", in: nested.url)
        let sibling = try makeDir("other", in: root)
        _ = try makeFile("weights.gguf.txt", in: sibling.url)
        let collector = Collector()
        collector.add([model, parent, sibling])
        #expect(collector.items == [parent, sibling])
        let review = await collector.folderReview(in: collector.items)
        #expect(review.unavailable.isEmpty)
        #expect(review.modelFolders == [parent.path])
        #expect(review.selected == [sibling.path])
        let result = await collector.deleteAll(includedPaths: [parent.path])
        #expect(result.deletedCount == 1)
        #expect(collector.items == [sibling])
        #expect(!FileManager.default.fileExists(atPath: model.path))
    }

    @Test("An enclosing folder cannot preselect a nested model store with extensionless files")
    func nestedModelStoreReview() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backup = try makeDir("home-backup", in: root)
        let home = try makeDir(".ollama", in: backup.url)
        let models = try makeDir("models", in: home.url)
        let blobs = try makeDir("blobs", in: models.url)
        _ = try makeFile("sha256-weights", in: blobs.url)
        let other = try makeDir("other", in: root)
        _ = try makeDir("models", in: other.url)
        let collector = Collector()
        collector.add([backup, other])
        let review = await collector.folderReview(in: collector.items)
        #expect(review.unavailable.isEmpty)
        #expect(review.modelFolders == [backup.path])
        #expect(review.selected == [other.path])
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

    @Test("stopping during a folder finishes that folder and leaves later selections queued")
    func stopAfterFolder() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("queue", in: root, size: 8)
        _ = try makeFile("a", in: folder.url)
        _ = try makeFile("b", in: folder.url)
        let later = try makeFile("later", in: root)
        let unchecked = try makeFile("unchecked", in: root)
        let collector = Collector()
        collector.add([folder, later, unchecked])
        let result = await collector.deleteAll(includedPaths: [folder.path, later.path]) { path in
            if path.hasSuffix("/a") {
                DispatchQueue.main.sync { collector.stopAfterCurrentItem() }
            }
        }
        #expect(result.deletedCount == 1 && result.estimatedBytes == 8)
        #expect(result.skippedCount == 1 && result.failures.isEmpty)
        #expect(collector.deletionProgress == nil)
        #expect(collector.items == [later, unchecked])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: later.path))
        #expect(FileManager.default.fileExists(atPath: unchecked.path))
        let retry = await collector.deleteAll(includedPaths: [later.path])
        #expect(retry.deletedCount == 1 && retry.skippedCount == 0)
        #expect(collector.items == [unchecked])
    }

    @Test("a cancelled deletion starts no work and preserves undo")
    func cancelledBeforeDeletion() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFile("keep", in: root)
        let collector = Collector()
        collector.add(target)
        let deletion = Task { await collector.deleteAll() }
        deletion.cancel()
        let result = await deletion.value
        #expect(result.skippedCount == 1 && result.failures.isEmpty)
        #expect(result.deletedCount == 0 && result.estimatedBytes == 0)
        #expect(collector.canUndo)
        #expect(FileManager.default.fileExists(atPath: target.path))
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
            MainActor.assumeIsolated { _ = collector.add(added) }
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
