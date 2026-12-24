import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct CollectedFile: Codable, Identifiable, Hashable, Sendable {
    let path: String
    let name: String
    let size: Int64
    let isDirectory: Bool
    // Keep the scan's identity in process. A drag exports only the existing payload.
    private(set) var scanIdentity: FileTree.HardLinkKey?
    private enum CodingKeys: String, CodingKey { case path, name, size, isDirectory }

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var formattedSize: String { ByteFormatter.formatFileSize(size) }

    init(path: String, name: String, size: Int64, isDirectory: Bool,
         scanIdentity: FileTree.HardLinkKey? = nil) {
        self.path = path
        self.name = name
        self.size = size
        self.isDirectory = isDirectory
        self.scanIdentity = scanIdentity
    }

    init(_ item: FolderItem) {
        self.init(path: item.path, name: item.name, size: item.size, isDirectory: item.isDirectory,
                  scanIdentity: item.scanIdentity)
    }
}
