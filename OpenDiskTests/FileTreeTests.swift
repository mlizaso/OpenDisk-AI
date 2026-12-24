import Foundation
import Testing
@testable import OpenDisk

@Suite("FileTree serialization")
struct FileTreeSerializationTests {
    @Test("Concurrent cache reads handle empty hard-link and device columns")
    func concurrentEmptyColumns() async {
        let empty = FileTree(rootName: "/").serializedData()
        let key = FileTree.HardLinkKey(device: UInt64(1), fileID: 7)
        let withDevice = FileTree(rootName: "/", rootIdentity: key).serializedData()
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    for _ in 0..<16 {
                        guard let tree = FileTree(serializedData: empty), tree.nodeCount == 1,
                              tree.identity(of: FileTree.rootID) == nil,
                              let tracked = FileTree(serializedData: withDevice),
                              tracked.identity(of: FileTree.rootID) == key else { return false }
                    }
                    return true
                }
            }
            for await valid in group { #expect(valid) }
        }
    }

    @Test("Small files keep their source device through adoption, compaction and cache replay")
    func smallFileDevices() throws {
        let root = FileTree.rootID
        let local = FileTree.HardLinkKey(device: UInt64(1), fileID: 50)
        let other = FileTree.HardLinkKey(device: UInt64.max, fileID: 50)
        var tree = FileTree(rootName: "/", rootIdentity: local)
        tree.addNode(name: "detached", parent: root, size: 3, isDirectory: false)
        let file = DirectoryFileEntry(name: "small", size: 4096, fileID: UInt64.max, linkCount: 1)
        tree.addScannedFile(file, under: root, device: 1)
        var sub = FileTree(rootName: "other", rootIdentity: other)
        sub.addScannedFile(file, under: root, device: -1)
        let directory = tree.addScannedDirectory(name: "other", under: root, key: other)
        tree.merge(sub, into: directory)
        tree.removeChild(named: "detached", of: root)
        tree.finishIncrementalUpdate()
        let decoded = try #require(FileTree(serializedData: tree.serializedData()))
        let sibling = try #require(decoded.child(of: root, named: "small"))
        let folder = try #require(decoded.child(of: root, named: "other"))
        let nested = try #require(decoded.child(of: folder, named: "small"))
        #expect(decoded.identity(of: root) == local && decoded.identity(of: folder) == other)
        #expect(decoded.identity(of: sibling) == FileTree.HardLinkKey(device: local.device, fileID: file.fileID))
        #expect(decoded.identity(of: nested) == FileTree.HardLinkKey(device: other.device, fileID: file.fileID))
        #expect(decoded.filesToRemeasure().isEmpty)
        #expect(decoded.hardLinkedNodes.isEmpty)
    }

    @Test("A cache with an unknown device cannot supply a scan identity")
    func invalidIdentityDevice() {
        let key = FileTree.HardLinkKey(device: UInt64(1), fileID: 8)
        var data = FileTree(rootName: "/", rootIdentity: key).serializedData()
        // The device index column immediately precedes the file IDs.
        data[data.endIndex - MemoryLayout<UInt64>.size - MemoryLayout<UInt16>.size] = 1
        #expect(FileTree(serializedData: data) == nil)
    }

    @Test("A wide scan keeps every file ID without scheduling a metadata read per small file")
    func wideIdentityCache() throws {
        let large = ProcessInfo.processInfo.environment["OPENDISK_SCALE"] == "1"
        let count = large ? 500_000 : 1_024
        let start = ContinuousClock.now
        var tree = FileTree(rootName: "/", rootIdentity: .init(device: UInt64(1), fileID: 1))
        tree.reserveCapacity(count + 1)
        for index in 0..<count {
            let file = DirectoryFileEntry(name: "file-\(index)", size: 4096, fileID: UInt64(index + 2), linkCount: 1)
            tree.addScannedFile(file, under: FileTree.rootID, device: 1)
        }
        let data = tree.serializedData()
        let decoded = try #require(FileTree(serializedData: data))
        #expect(decoded.nodeCount == count + 1 && decoded.filesToRemeasure().isEmpty)
        #expect((0..<count).allSatisfy {
            decoded.identity(of: FileTree.NodeID($0 + 1)) == FileTree.HardLinkKey(device: UInt64(1), fileID: UInt64($0 + 2))
        })
        if large {
            print("Inventory scale · disk identity replay · \(count) files · \(data.count) bytes · \(start.duration(to: .now))")
        }
    }

    @Test("binary roundtrip preserves structure, sizes and names")
    func serializationRoundtrip() throws {
        var tree = FileTree(rootName: "/Volumes/T")
        let docs = tree.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "report — épreuve.pdf", parent: docs, size: 50_000, isDirectory: false)
        let nested = tree.addNode(name: "nested", parent: docs, size: 0, isDirectory: true)
        tree.addNode(name: "deep.bin", parent: nested, size: 123, isDirectory: false)
        tree.addNode(name: "movie.mov", parent: FileTree.rootID, size: 2_000_000, isDirectory: false)

        let decoded = try #require(FileTree(serializedData: tree.serializedData()))
        #expect(decoded.nodeCount == tree.nodeCount)

        var expected = tree
        var roundtripped = decoded
        expected.rollUpDirectorySizes()
        roundtripped.rollUpDirectorySizes()
        #expect(roundtripped.size(of: FileTree.rootID) == expected.size(of: FileTree.rootID))

        let decodedDocs = try #require(roundtripped.child(of: FileTree.rootID, named: "Documents"))
        #expect(roundtripped.isDirectory(decodedDocs))
        #expect(roundtripped.child(of: decodedDocs, named: "report — épreuve.pdf") != nil)
        #expect(roundtripped.nodeID(atComponents: "Documents/nested/deep.bin".split(separator: "/")) != nil)
        #expect(roundtripped.path(of: decodedDocs) == "/Volumes/T/Documents")
    }

    @Test("malformed blobs are rejected, not crashed on")
    func malformedDataRejected() {
        #expect(FileTree(serializedData: Data()) == nil)
        #expect(FileTree(serializedData: Data([1, 2, 3, 4, 5])) == nil)

        var tree = FileTree(rootName: "/")
        tree.addNode(name: "a", parent: FileTree.rootID, size: 1, isDirectory: false)
        var blob = tree.serializedData()
        blob.removeLast(8)
        #expect(FileTree(serializedData: blob) == nil)
        var extra = tree.serializedData()
        extra.append(0)
        #expect(FileTree(serializedData: extra) == nil)
    }

    @Test("cache decoding rejects inconsistent tree relationships and invalid child names")
    func invalidTreesRejected() {
        var tree = FileTree(rootName: "/")
        let file = tree.addNode(name: "a", parent: FileTree.rootID, size: 1, isDirectory: false)
        var repeated = tree
        repeated.link(file, under: FileTree.rootID)
        #expect(FileTree(serializedData: repeated.serializedData()) == nil)

        var nested = tree
        nested.addNode(name: "b", parent: file, size: 2, isDirectory: false)
        #expect(FileTree(serializedData: nested.serializedData()) == nil)

        tree.addNode(name: "nested/file", parent: FileTree.rootID, size: 2, isDirectory: false)
        #expect(FileTree(serializedData: tree.serializedData()) == nil)
    }
}

@Suite("FileTree")
struct FileTreeTests {
    private func makeSampleTree() -> FileTree {
        var tree = FileTree(rootName: "/")
        let users = tree.addNode(name: "Users", parent: FileTree.rootID, size: 0, isDirectory: true)
        let alice = tree.addNode(name: "alice", parent: users, size: 0, isDirectory: true)
        tree.addNode(name: "big.bin", parent: alice, size: 4_096, isDirectory: false)
        tree.addNode(name: "b.txt", parent: users, size: 50, isDirectory: false)
        tree.addNode(name: "a.txt", parent: FileTree.rootID, size: 100, isDirectory: false)
        return tree
    }

    @Test("rolls file sizes up into every ancestor directory")
    func rollUpAggregatesSizes() {
        var tree = makeSampleTree()
        tree.rollUpDirectorySizes()

        #expect(tree.size(of: FileTree.rootID) == 4_246)
        let users = tree.child(of: FileTree.rootID, named: "Users")!
        #expect(tree.size(of: users) == 4_146)
        let alice = tree.child(of: users, named: "alice")!
        #expect(tree.size(of: alice) == 4_096)
    }

    @Test("resolves nodes by path components and rebuilds paths")
    func pathResolutionRoundTrips() throws {
        let tree = makeSampleTree()
        let path = "Users/alice/big.bin"
        let node = tree.nodeID(atComponents: path.split(separator: "/"))
        let big = try #require(node)
        #expect(tree.name(of: big) == "big.bin")
        #expect(tree.path(of: big) == "/Users/alice/big.bin")
        #expect(tree.nodeID(atComponents: "Users/nobody".split(separator: "/")) == nil)
    }

    @Test("childCount tracks direct children only")
    func childCounts() {
        let tree = makeSampleTree()
        #expect(tree.childCount(of: FileTree.rootID) == 2)
        let users = tree.child(of: FileTree.rootID, named: "Users")!
        #expect(tree.childCount(of: users) == 2)
    }

    @Test("removeChild detaches a subtree from totals")
    func removeChildExcludesSubtree() {
        var tree = makeSampleTree()
        tree.removeChild(named: "Users", of: FileTree.rootID)
        tree.rollUpDirectorySizes()

        #expect(tree.size(of: FileTree.rootID) == 100)
        #expect(tree.child(of: FileTree.rootID, named: "Users") == nil)
        #expect(tree.childCount(of: FileTree.rootID) == 1)
    }

    @Test("merge combines same-named directories recursively")
    func mergeCombinesFirmlinkStyleTrees() {
        var system = FileTree(rootName: "/")
        let sysUsr = system.addNode(name: "usr", parent: FileTree.rootID, size: 0, isDirectory: true)
        let sysBin = system.addNode(name: "bin", parent: sysUsr, size: 0, isDirectory: true)
        system.addNode(name: "ls", parent: sysBin, size: 200, isDirectory: false)

        var data = FileTree(rootName: "/")
        let dataUsr = data.addNode(name: "usr", parent: FileTree.rootID, size: 0, isDirectory: true)
        let local = data.addNode(name: "local", parent: dataUsr, size: 0, isDirectory: true)
        data.addNode(name: "tool", parent: local, size: 300, isDirectory: false)
        let users = data.addNode(name: "Users", parent: FileTree.rootID, size: 0, isDirectory: true)
        data.addNode(name: "file", parent: users, size: 700, isDirectory: false)

        system.merge(data)
        system.rollUpDirectorySizes()

        #expect(system.size(of: FileTree.rootID) == 1_200)
        #expect(system.children(of: FileTree.rootID).count == 2)
        let mergedUsr = system.child(of: FileTree.rootID, named: "usr")!
        #expect(system.size(of: mergedUsr) == 500)
        #expect(system.child(of: mergedUsr, named: "bin") != nil)
        #expect(system.child(of: mergedUsr, named: "local") != nil)
    }

    @Test("merge into a nested target grafts a volume in place")
    func mergeIntoNestedNode() {
        var base = FileTree(rootName: "/")
        let sys = base.addNode(name: "System", parent: FileTree.rootID, size: 0, isDirectory: true)
        let volumes = base.addNode(name: "Volumes", parent: sys, size: 0, isDirectory: true)
        let vm = base.addNode(name: "VM", parent: volumes, size: 0, isDirectory: true)

        var vmTree = FileTree(rootName: "/System/Volumes/VM")
        vmTree.addNode(name: "swapfile0", parent: FileTree.rootID, size: 1_024, isDirectory: false)

        base.merge(vmTree, into: vm)
        base.rollUpDirectorySizes()

        #expect(base.size(of: vm) == 1_024)
        #expect(base.size(of: FileTree.rootID) == 1_024)
    }

    @Test("a partially read volume marks its mount point only while it is in the scan")
    func unreadableMountPoint() {
        var base = FileTree(rootName: "/")
        let mount = base.addNode(name: "Volume", parent: FileTree.rootID, size: 0, isDirectory: true)
        var partial = FileTree(rootName: "/Volume")
        partial.markUnreadable(FileTree.rootID)
        #expect(!partial.hasUnreadableSubfolders)
        base.merge(partial, into: mount)
        #expect(base.isUnreadable(mount) && base.hasUnreadableSubfolders)
        base.removeChild(named: "Volume", of: FileTree.rootID)
        base.rollUpDirectorySizes()
        #expect(!base.hasUnreadableSubfolders)
    }

    @Test("unlinked and mutually-cyclic nodes neither hang nor count")
    func malformedLinksDoNotLoop() {
        var tree = FileTree(rootName: "/")
        let a = tree.appendUnlinked(name: "a", size: 0, isDirectory: true)
        let b = tree.appendUnlinked(name: "b", size: 0, isDirectory: true)
        let file = tree.appendUnlinked(name: "f", size: 10, isDirectory: false)
        tree.link(file, under: FileTree.rootID)
        tree.link(a, under: b)
        tree.link(b, under: a)
        tree.rollUpDirectorySizes()
        #expect(tree.size(of: FileTree.rootID) == 10)
    }
}
