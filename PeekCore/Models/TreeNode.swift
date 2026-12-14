import Foundation
import UniformTypeIdentifiers

/// Metadata required to extract a single entry on-demand from an archive.
public enum ArchiveEntryLocation: Sendable, Hashable {
    case zip(
        localHeaderOffset: UInt64,
        compressionMethod: UInt16,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        crc32: UInt32
    )
    case tar(
        dataOffset: UInt64,
        size: UInt64,
        isGzipped: Bool
    )
    case bsdtar(
        entryPath: String
    )
}

public enum PeekSortOrder: String, CaseIterable, Sendable {
    case name = "Name"
    case size = "Size"
    case date = "Date"
}

/// Unified tree node representing a file or directory inside either a filesystem folder or an archive.
public struct TreeNode: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let relativePath: String
    public let url: URL?
    public let isDirectory: Bool
    public let isHidden: Bool
    public let size: Int64
    public var computedSize: Int64?
    public let compressedSize: Int64?
    public let modifiedDate: Date?
    public var children: [TreeNode]
    public var hasLoadedChildren: Bool
    public let archiveLocation: ArchiveEntryLocation?

    public init(
        id: String,
        name: String,
        relativePath: String,
        url: URL? = nil,
        isDirectory: Bool,
        isHidden: Bool,
        size: Int64,
        computedSize: Int64? = nil,
        compressedSize: Int64? = nil,
        modifiedDate: Date? = nil,
        children: [TreeNode] = [],
        hasLoadedChildren: Bool = true,
        archiveLocation: ArchiveEntryLocation? = nil
    ) {
        self.id = id
        self.name = name
        self.relativePath = relativePath
        self.url = url
        self.isDirectory = isDirectory
        self.isHidden = isHidden
        self.size = size
        self.computedSize = computedSize
        self.compressedSize = compressedSize
        self.modifiedDate = modifiedDate
        self.children = children
        self.hasLoadedChildren = hasLoadedChildren
        self.archiveLocation = archiveLocation
    }

    /// File extension lowercased, empty if none or directory.
    public var fileExtension: String {
        guard !isDirectory else { return "" }
        return (name as NSString).pathExtension.lowercased()
    }

    /// Uniform Type Identifier inferred from filename.
    public var contentType: UTType? {
        if isDirectory { return .folder }
        let ext = fileExtension
        guard !ext.isEmpty else { return .data }
        return UTType(filenameExtension: ext) ?? .data
    }

    /// Total number of non-directory (or all) descendants.
    public var totalFileCount: Int {
        if !isDirectory { return 1 }
        return children.reduce(0) { $0 + $1.totalFileCount }
    }

    /// Total number of items (files + subdirectories) recursively.
    public var totalItemCount: Int {
        children.reduce(0) { $0 + 1 + $1.totalItemCount }
    }

    /// Recursive uncompressed byte size.
    public var recursiveSize: Int64 {
        if !isDirectory { return size }
        if let computedSize { return computedSize }
        return children.reduce(0) { $0 + $1.recursiveSize }
    }

    /// Best known byte size for display and sorting.
    public var displaySize: Int64 {
        if !isDirectory { return size }
        if let computedSize { return computedSize }
        return hasLoadedChildren ? recursiveSize : 0
    }

    /// Recursive compressed byte size (if available).
    public var recursiveCompressedSize: Int64? {
        if !isDirectory { return compressedSize }
        let childSizes = children.compactMap { $0.recursiveCompressedSize }
        return childSizes.isEmpty ? nil : childSizes.reduce(0, +)
    }

    /// Returns a filtered tree matching `query` (case-insensitive) and `showHidden`.
    public func filtered(query: String, showHidden: Bool) -> [TreeNode] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return children.compactMap { $0.filterNode(query: trimmed, showHidden: showHidden) }
    }

    private func filterNode(query: String, showHidden: Bool) -> TreeNode? {
        if !showHidden && isHidden {
            return nil
        }

        if query.isEmpty {
            if isDirectory {
                let filteredChildren = children.compactMap { $0.filterNode(query: query, showHidden: showHidden) }
                var copy = self
                copy.children = filteredChildren
                return copy
            }
            return self
        }

        let nameMatches = name.localizedCaseInsensitiveContains(query)
        if isDirectory {
            let filteredChildren = children.compactMap { $0.filterNode(query: query, showHidden: showHidden) }
            if nameMatches || !filteredChildren.isEmpty {
                var copy = self
                copy.children = filteredChildren
                return copy
            }
            return nil
        } else {
            return nameMatches ? self : nil
        }
    }

    /// Sorts children recursively: directories first, then by `order`.
    public mutating func sortRecursively(by order: PeekSortOrder = .name) {
        children.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            switch order {
            case .name:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .size:
                let lSize = lhs.displaySize
                let rSize = rhs.displaySize
                if lSize != rSize { return lSize > rSize }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .date:
                let lDate = lhs.modifiedDate ?? .distantPast
                let rDate = rhs.modifiedDate ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        for index in children.indices {
            children[index].sortRecursively(by: order)
        }
    }
}

/// Summary statistics for a loaded folder or archive.
public struct PeekSummary: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case folder
        case archive(format: String)
    }

    public let kind: Kind
    public let title: String
    public let sourceURL: URL
    public let itemCount: Int
    public let totalSize: Int64
    public let compressedSize: Int64?

    public init(
        kind: Kind,
        title: String,
        sourceURL: URL,
        itemCount: Int,
        totalSize: Int64,
        compressedSize: Int64? = nil
    ) {
        self.kind = kind
        self.title = title
        self.sourceURL = sourceURL
        self.itemCount = itemCount
        self.totalSize = totalSize
        self.compressedSize = compressedSize
    }

    public var compressionRatioPercent: Int? {
        guard let compressed = compressedSize, totalSize > 0 else { return nil }
        let ratio = (1.0 - (Double(compressed) / Double(totalSize))) * 100.0
        return max(0, min(99, Int(ratio.rounded())))
    }
}

/// Result of loading a folder or archive.
public struct PeekLoadResult: Sendable {
    public let root: TreeNode
    public let summary: PeekSummary

    public init(root: TreeNode, summary: PeekSummary) {
        self.root = root
        self.summary = summary
    }
}
