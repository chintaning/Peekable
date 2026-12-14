import Foundation

/// Intermediate flat entry parsed from an archive table of contents.
struct ArchiveRawEntry: Sendable {
    let path: String
    let isDirectory: Bool
    let size: Int64
    let compressedSize: Int64?
    let modifiedDate: Date?
    let location: ArchiveEntryLocation?
}

/// Builds a hierarchical `TreeNode` tree from flat archive entries without duplicating tree-assembly logic.
enum TreeBuilder {
    private final class MutableNode {
        let name: String
        let relativePath: String
        var isDirectory: Bool
        var size: Int64
        var compressedSize: Int64?
        var modifiedDate: Date?
        var location: ArchiveEntryLocation?
        var childrenMap: [String: MutableNode] = [:]

        init(
            name: String,
            relativePath: String,
            isDirectory: Bool,
            size: Int64 = 0,
            compressedSize: Int64? = nil,
            modifiedDate: Date? = nil,
            location: ArchiveEntryLocation? = nil
        ) {
            self.name = name
            self.relativePath = relativePath
            self.isDirectory = isDirectory
            self.size = size
            self.compressedSize = compressedSize
            self.modifiedDate = modifiedDate
            self.location = location
        }

        func toTreeNode(archivePrefix: String) -> TreeNode {
            let sortedChildren = childrenMap.values.map { $0.toTreeNode(archivePrefix: archivePrefix) }
            var node = TreeNode(
                id: "\(archivePrefix)::\(relativePath)",
                name: name,
                relativePath: relativePath,
                url: nil,
                isDirectory: isDirectory,
                isHidden: name.hasPrefix("."),
                size: isDirectory ? 0 : size,
                compressedSize: isDirectory ? nil : compressedSize,
                modifiedDate: modifiedDate,
                children: sortedChildren,
                archiveLocation: location
            )
            node.sortRecursively()
            return node
        }
    }

    static func buildRoot(
        archiveURL: URL,
        format: String,
        entries: [ArchiveRawEntry]
    ) -> PeekLoadResult {
        let rootName = archiveURL.lastPathComponent
        let root = MutableNode(name: rootName, relativePath: "", isDirectory: true)
        let prefix = archiveURL.path

        for entry in entries {
            let normalized = normalizePath(entry.path)
            guard !normalized.isEmpty else { continue }
            let components = normalized.split(separator: "/").map(String.init)
            guard !components.isEmpty else { continue }

            // Skip macOS resource fork metadata clutter if desired? Keep it visible under hidden/normal
            // or let standard filtering handle dotfiles (._* starts with "." so isHidden = true).
            var current = root
            var builtPath = ""

            for (idx, component) in components.enumerated() {
                builtPath = builtPath.isEmpty ? component : "\(builtPath)/\(component)"
                let isLast = (idx == components.count - 1)

                if let existing = current.childrenMap[component] {
                    if isLast {
                        existing.isDirectory = existing.isDirectory || entry.isDirectory
                        if !entry.isDirectory {
                            existing.size = entry.size
                            existing.compressedSize = entry.compressedSize
                            existing.modifiedDate = entry.modifiedDate
                            existing.location = entry.location
                        }
                    }
                    current = existing
                } else {
                    let child = MutableNode(
                        name: component,
                        relativePath: builtPath,
                        isDirectory: isLast ? entry.isDirectory : true,
                        size: isLast ? entry.size : 0,
                        compressedSize: isLast ? entry.compressedSize : nil,
                        modifiedDate: isLast ? entry.modifiedDate : nil,
                        location: isLast ? entry.location : nil
                    )
                    current.childrenMap[component] = child
                    current = child
                }
            }
        }

        var treeRoot = root.toTreeNode(archivePrefix: prefix)
        treeRoot.sortRecursively()

        let totalUncompressed = treeRoot.recursiveSize
        let totalCompressed = treeRoot.recursiveCompressedSize
        let totalItems = treeRoot.totalItemCount

        let summary = PeekSummary(
            kind: .archive(format: format),
            title: rootName,
            sourceURL: archiveURL,
            itemCount: totalItems,
            totalSize: totalUncompressed,
            compressedSize: totalCompressed
        )
        return PeekLoadResult(root: treeRoot, summary: summary)
    }

    static func normalizePath(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("./") {
            s.removeFirst(2)
        }
        while s.hasPrefix("/") {
            s.removeFirst()
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    /// Safely resolves a relative archive path inside `destinationFolder`, preventing path traversal (`..`).
    static func safeDestinationURL(in destinationFolder: URL, relativePath: String) -> URL? {
        let normalized = normalizePath(relativePath)
        guard !normalized.isEmpty else { return nil }
        let components = normalized.split(separator: "/").map(String.init)
        guard !components.contains(".."), !components.contains(".") else { return nil }
        var target = destinationFolder
        for part in components {
            target.appendPathComponent(part)
        }
        return target
    }
}
