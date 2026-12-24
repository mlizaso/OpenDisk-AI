import Foundation
import Testing
@testable import OpenDisk

@Suite("Search index")
struct SearchIndexTests {
    @Test("Queued folders immediately hide their descendants without swallowing similar names")
    func collectedSubtrees() {
        let paths: Set<String> = ["/Users/Example/cache", "/tmp/café"]
        #expect(paths.containsPathOrAncestor(of: "/Users/Example/cache"))
        #expect(paths.containsPathOrAncestor(of: "/Users/Example/cache/nested/file"))
        #expect(paths.containsPathOrAncestor(of: "/tmp/cafe\u{301}/file"))
        #expect(!paths.containsPathOrAncestor(of: "/Users/Example/cache-old"))
        #expect(!paths.containsPathOrAncestor(of: "/Users/Example"))
        #expect(!paths.containsPathOrAncestor(of: "::hidden"))
        #expect(Set(["/"]).containsPathOrAncestor(of: "/Users/Example"))
    }

    private func makeTree() -> FileTree {
        var tree = FileTree(rootName: "/Volumes/T")
        let docs = tree.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "Report Final.pdf", parent: docs, size: 900, isDirectory: false)
        let drafts = tree.addNode(name: "drafts", parent: docs, size: 0, isDirectory: true)
        tree.addNode(name: "report-old.PDF", parent: drafts, size: 300, isDirectory: false)
        tree.addNode(name: "Caches", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "movie.mov", parent: FileTree.rootID, size: 2_000, isDirectory: false)
        tree.rollUpDirectorySizes()
        return tree
    }

    @Test("case-insensitive name match, largest first, with real paths")
    func basicMatch() async {
        let index = SearchIndex(tree: makeTree())
        let results = await index.search(query: "rEpOrT", scope: .all)
        #expect(results.totalMatches == 2)
        #expect(results.items.map(\.name) == ["Report Final.pdf", "report-old.PDF"])
        #expect(results.items.first?.path == "/Volumes/T/Documents/Report Final.pdf")
        #expect(results.items.first?.size == 900)
    }

    @Test("scope narrows to folders or files")
    func scopes() async {
        let index = SearchIndex(tree: makeTree())
        let folders = await index.search(query: "d", scope: .folders)
        #expect(Set(folders.items.map(\.name)) == ["Documents", "drafts"])
        let allDirectories = folders.items.allSatisfy(\.isDirectory)
        #expect(allDirectories)

        let files = await index.search(query: "d", scope: .files)
        #expect(Set(files.items.map(\.name)) == ["Report Final.pdf", "report-old.PDF"])
        let anyDirectory = files.items.contains(where: \.isDirectory)
        #expect(!anyDirectory)
    }

    @Test("multiple tokens AND together")
    func multiToken() async {
        let index = SearchIndex(tree: makeTree())
        let results = await index.search(query: "report old", scope: .all)
        #expect(results.items.map(\.name) == ["report-old.PDF"])
    }

    @Test("pasted paths with spaces resolve only inside the active scan and filters")
    func pastedPaths() async {
        let index = SearchIndex(tree: makeTree())
        let docs = "/Volumes/T/Documents"
        let report = docs + "/Report Final.pdf"
        let result = await index.search(query: report, scope: .files, within: docs)
        #expect(result.items.map(\.path) == [report])
        let folder = await index.search(query: docs + "/", scope: .folders)
        #expect(folder.items.map(\.path) == [docs])
        for query in [docs, "/Volumes/T-old/Documents/Report Final.pdf", report + ".bak", "/Volumes/T"] {
            #expect(await index.search(query: query, scope: .files).totalMatches == 0)
        }
        #expect(await index.search(query: report, scope: .all, excluding: [docs]).items.isEmpty)
        #expect(await index.search(query: report, scope: .files, within: docs + "/drafts").items.isEmpty)
        #expect(await index.search(query: report, scope: .files, minimumSize: 901).items.isEmpty)
    }

    @Test("largest files includes extensionless names and combines size, scope and name filters")
    func browseLargest() async {
        var tree = makeTree()
        tree.addNode(name: "README", parent: FileTree.rootID, size: 1_500, isDirectory: false)
        let index = SearchIndex(tree: tree)
        let files = await index.search(query: "", scope: .files, minimumSize: 900, browse: true)
        #expect(files.totalMatches == 3)
        #expect(files.items.map(\.name) == ["movie.mov", "README", "Report Final.pdf"])
        let folders = await index.search(query: "  ", scope: .folders, minimumSize: 301, browse: true)
        #expect(folders.items.map(\.name) == ["Documents"])
        let named = await index.search(query: "report pdf", scope: .files, minimumSize: 301, browse: true)
        #expect(named.items.map(\.name) == ["Report Final.pdf"])
        let blank = await index.search(query: "  ", scope: .files, minimumSize: 900)
        #expect(blank.totalMatches == 0)
    }

    @Test("pasting a path preserves trailing spaces and an explicit directory suffix")
    func exactPathWhitespace() async {
        var tree = FileTree(rootName: "/Volumes/Test")
        for name in ["report", "report "] {
            tree.addNode(name: name, parent: FileTree.rootID, size: 8192, isDirectory: false)
        }
        let index = SearchIndex(tree: tree)
        let file = "/Volumes/Test/report "
        let result = await index.search(query: file, scope: .all)
        #expect(result.items.map(\.path) == [file])
        #expect(await index.search(query: file + "/", scope: .all).items.isEmpty)
        #expect(await index.search(query: file + " ", scope: .all).items.isEmpty)
    }

    @Test("folder and Collector filters apply before limiting the largest results")
    func browseWithinFolder() async {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        let folder = tree.addNode(name: "Downloads", parent: FileTree.rootID, size: 0, isDirectory: true)
        let queued = tree.addNode(name: "Queued", parent: folder, size: 0, isDirectory: true)
        let kept = tree.addNode(name: "Kept", parent: folder, size: 0, isDirectory: true)
        let sibling = tree.addNode(name: "Downloads-old", parent: FileTree.rootID, size: 0, isDirectory: true)
        for i in 0...SearchIndex.resultLimit {
            tree.addNode(name: "file-\(i)", parent: queued, size: 20_000, isDirectory: false)
            tree.addNode(name: "file-\(i)", parent: sibling, size: 30_000, isDirectory: false)
        }
        tree.addNode(name: "file-root", parent: FileTree.rootID, size: 40_000, isDirectory: false)
        tree.addNode(name: "file-small", parent: folder, size: 1_000, isDirectory: false)
        tree.addNode(name: "file-large", parent: kept, size: 2_000, isDirectory: false)
        tree.rollUpDirectorySizes()
        let index = SearchIndex(tree: tree)
        let path = root + "/Downloads"
        let results = await index.search(query: "", scope: .all, excluding: [path + "/Queued"],
                                         within: path, browse: true)
        #expect(results.totalMatches == 3)
        #expect(Set(results.items.map(\.name)) == ["Kept", "file-large", "file-small"])
        let named = await index.search(query: "file", scope: .files, excluding: [path + "/Queued"],
                                       within: path, minimumSize: 2_000)
        #expect(named.items.map(\.path) == [path + "/Kept/file-large"])
        let hidden = await index.search(query: "", scope: .files, excluding: [path],
                                        within: path + "/Kept", browse: true)
        #expect(hidden.totalMatches == 0)
        for missing in [path + "/unknown", path + "/file-small", "/Volumes/Other"] {
            let unavailable = await index.search(query: "file", scope: .files, within: missing)
            #expect(unavailable.items.isEmpty)
        }
    }

    @Test("decomposed (NFD) names match precomposed (NFC) queries")
    func unicodeNormalization() async {
        var tree = FileTree(rootName: "/")
        tree.addNode(
            name: "cafe\u{0301}.txt", parent: FileTree.rootID, size: 10, isDirectory: false
        )
        tree.rollUpDirectorySizes()
        let index = SearchIndex(tree: tree)
        let results = await index.search(query: "Café", scope: .all)
        #expect(results.totalMatches == 1)
    }

    @Test("unlinked garbage nodes never match")
    func garbageExcluded() async {
        var tree = makeTree()
        tree.removeChild(named: "Documents", of: FileTree.rootID)
        let index = SearchIndex(tree: tree)
        let results = await index.search(query: "report", scope: .all)
        #expect(results.totalMatches == 0)
    }

    @Test("root node's path-name never matches; blank queries return nothing")
    func rootAndBlankExcluded() async {
        let index = SearchIndex(tree: makeTree())
        let root = await index.search(query: "Volumes", scope: .all)
        #expect(root.totalMatches == 0)
        let blank = await index.search(query: "   ", scope: .all)
        #expect(blank.totalMatches == 0)
        #expect(blank.items.isEmpty)
    }

    @Test("results cap at the display limit but report the true total")
    func resultLimit() async {
        var tree = FileTree(rootName: "/")
        for i in 0..<(SearchIndex.resultLimit + 50) {
            tree.addNode(
                name: "chunk-\(i).bin", parent: FileTree.rootID,
                size: Int64(i), isDirectory: false
            )
        }
        tree.rollUpDirectorySizes()
        let index = SearchIndex(tree: tree)
        let results = await index.search(query: "chunk", scope: .all)
        #expect(results.totalMatches == SearchIndex.resultLimit + 50)
        #expect(results.items.count == SearchIndex.resultLimit)
        #expect(results.items.first?.size == Int64(SearchIndex.resultLimit + 49))

        let queued = Set(results.items.map(\.path))
        let remaining = await index.search(query: "chunk", scope: .files, excluding: queued)
        #expect(remaining.totalMatches == 50)
        #expect(remaining.items.count == 50)
        #expect(remaining.items.first?.size == 49)
        #expect(remaining.items.allSatisfy { !queued.contains($0.path) })
    }

    @Test("a collected folder excludes all descendants before ranking, without hiding similar siblings")
    func excludeFolder() async {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        let folder = tree.addNode(name: "cache", parent: FileTree.rootID, size: 0, isDirectory: true)
        let nested = tree.addNode(name: "nested", parent: folder, size: 0, isDirectory: true)
        for i in 0...SearchIndex.resultLimit {
            tree.addNode(name: "chunk-\(i)", parent: nested, size: 100, isDirectory: false)
        }
        let sibling = tree.addNode(name: "cache-old", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "chunk-0", parent: sibling, size: 1, isDirectory: false)
        tree.rollUpDirectorySizes()
        let index = SearchIndex(tree: tree)
        let result = await index.search(query: "chunk", scope: .files, excluding: [root + "/cache"])
        #expect(result.totalMatches == 1)
        #expect(result.items.map(\.path) == [root + "/cache-old/chunk-0"])
        let inside = await index.search(query: "chunk", scope: .all, excluding: ["/Volumes"])
        #expect(inside.totalMatches == 0 && inside.items.isEmpty)
    }

    @Test("larger hits displace the last equally sized result in scan order")
    func stableCutoff() async {
        var tree = FileTree(rootName: "/")
        for i in 0..<SearchIndex.resultLimit {
            tree.addNode(name: "part-\(i)", parent: FileTree.rootID, size: 2, isDirectory: false)
        }
        tree.addNode(name: "part-big", parent: FileTree.rootID, size: 3, isDirectory: false)
        let result = await SearchIndex(tree: tree).search(query: "part", scope: .files)
        #expect(result.items.count == SearchIndex.resultLimit)
        #expect(result.items.first?.name == "part-big")
        #expect(result.items.contains { $0.name == "part-0" })
        #expect(!result.items.contains { $0.name == "part-\(SearchIndex.resultLimit - 1)" })
    }

    @Test("Collector exclusions use the full path when siblings in different folders share a name")
    func excludePath() async {
        var tree = makeTree()
        tree.addNode(name: "Report Final.pdf", parent: FileTree.rootID, size: 800, isDirectory: false)
        let index = SearchIndex(tree: tree)
        let results = await index.search(query: "Report Final", scope: .files,
                                         excluding: ["/Volumes/T/Documents/Report Final.pdf"])
        #expect(results.totalMatches == 1)
        #expect(results.items.map(\.path) == ["/Volumes/T/Report Final.pdf"])
    }
}
