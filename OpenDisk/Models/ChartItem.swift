import Foundation

struct ChartItem: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case file
        case directory
        case synthetic
    }

    var id: String { path }

    let name: String
    let path: String
    let size: Int64
    let depth: Int
    let relStart: Double
    let relSize: Double
    let fractionOfRoot: Double
    let kind: Kind
    let scanIdentity: FileTree.HardLinkKey?
    let hasHiddenChildren: Bool
    let children: [ChartItem]

    static let maxDepth = 5
    static let minVisibleFraction = 0.0015

    static func build(
        from tree: FileTree,
        at node: FileTree.NodeID,
        name: String,
        path: String
    ) -> ChartItem {
        buildItem(
            tree: tree, node: node, name: name, path: path,
            depth: 0, relStart: 0, relSize: 100, fractionOfRoot: 1
        )
    }

    private static func buildItem(
        tree: FileTree,
        node: FileTree.NodeID,
        name: String,
        path: String,
        depth: Int,
        relStart: Double,
        relSize: Double,
        fractionOfRoot: Double
    ) -> ChartItem {
        let isDirectory = tree.isDirectory(node)
        let totalSize = tree.size(of: node)
        let parentSize = max(totalSize, 1)
        var children: [ChartItem] = []
        var cursor = 0.0

        if isDirectory && depth < maxDepth {
            let prefix = path.directoryPrefix
            func shareOfParent(_ child: FileTree.NodeID) -> Double {
                Double(tree.size(of: child)) / Double(parentSize) * 100
            }
            // Sort only children large enough to draw, even in very wide folders.
            let visible = tree.childrenSortedForDisplay(of: node) {
                fractionOfRoot * shareOfParent($0) / 100 >= minVisibleFraction
            }
            for child in visible {
                let share = shareOfParent(child)
                let childFraction = fractionOfRoot * share / 100
                let childName = tree.name(of: child)
                children.append(buildItem(
                    tree: tree, node: child, name: childName,
                    path: prefix + childName,
                    depth: depth + 1, relStart: cursor, relSize: share,
                    fractionOfRoot: childFraction
                ))
                cursor += share
            }
        }

        return ChartItem(
            name: name, path: path, size: totalSize,
            depth: depth, relStart: relStart, relSize: relSize,
            fractionOfRoot: fractionOfRoot,
            kind: isDirectory ? .directory : .file,
            scanIdentity: tree.identity(of: node),
            hasHiddenChildren: isDirectory && depth >= maxDepth && tree.childCount(of: node) > 0,
            children: children
        )
    }
}
