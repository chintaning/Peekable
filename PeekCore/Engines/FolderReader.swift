import Foundation

public enum FolderReaderError: LocalizedError, Sendable {
    case notADirectory(URL)
    case unreadable(URL)

    public var errorDescription: String? {
        switch self {
        case .notADirectory(let url):
            return "Not a directory: \(url.lastPathComponent)"
        case .unreadable(let url):
            return "Unable to read directory: \(url.lastPathComponent)"
        }
    }
}

/// Fast async directory tree reader using FileManager.
public enum FolderReader {
    private static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .fileSizeKey,
        .contentModificationDateKey,
        .isHiddenKey
    ]

    /// Loads only the top-level directory contents immediately (<15ms even on huge trees).
    /// Subdirectories start with `hasLoadedChildren = false` and are loaded on expand.
    public static func loadTopLevel(url: URL) async throws -> PeekLoadResult {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                throw FolderReaderError.notADirectory(url)
            }

            let rootName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            let children = try readDirectChildren(of: url, basePath: "", fileManager: fm)

            var root = TreeNode(
                id: url.path,
                name: rootName,
                relativePath: "",
                url: url,
                isDirectory: true,
                isHidden: false,
                size: 0,
                modifiedDate: nil,
                children: children,
                hasLoadedChildren: true
            )
            root.sortRecursively()

            let summary = PeekSummary(
                kind: .folder,
                title: rootName,
                sourceURL: url,
                itemCount: root.children.count,
                totalSize: root.recursiveSize,
                compressedSize: nil
            )
            return PeekLoadResult(root: root, summary: summary)
        }.value
    }

    /// Loads direct children of a single subdirectory when expanded in the UI.
    public static func loadDirectChildren(of directoryURL: URL, basePath: String) async throws -> [TreeNode] {
        try await Task.detached(priority: .userInitiated) {
            let children = try readDirectChildren(
                of: directoryURL,
                basePath: basePath,
                fileManager: FileManager.default
            )
            return children.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }.value
    }

    /// Computes total recursive byte size of a directory in the background.
    public static func computeDirectorySize(url: URL, maxFiles: Int = 100_000) async -> Int64 {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsPackageDescendants]
            ) else {
                return 0
            }

            var total: Int64 = 0
            var visited = 0
            while let itemURL = enumerator.nextObject() as? URL {
                if Task.isCancelled || visited >= maxFiles { break }
                visited += 1
                if let values = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   values.isRegularFile == true {
                    total += Int64(values.fileSize ?? 0)
                }
            }
            return total
        }.value
    }

    /// Searches recursively inside a folder for items matching `query`.
    public static func searchDeep(
        in rootURL: URL,
        query: String,
        showHidden: Bool,
        maxResults: Int = 250,
        maxScanned: Int = 40_000
    ) async -> [TreeNode] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
            var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
            if !showHidden {
                options.insert(.skipsHiddenFiles)
            }

            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: keys,
                options: options
            ) else {
                return []
            }

            let rootPath = rootURL.path
            let keySet = Set(keys)
            var matches: [TreeNode] = []
            var scanned = 0

            while let itemURL = enumerator.nextObject() as? URL {
                if Task.isCancelled || matches.count >= maxResults || scanned >= maxScanned {
                    break
                }
                scanned += 1
                let name = itemURL.lastPathComponent
                if name.localizedCaseInsensitiveContains(trimmed) {
                    let values = try? itemURL.resourceValues(forKeys: keySet)
                    let isSymlink = values?.isSymbolicLink ?? false
                    let isDir = (values?.isDirectory ?? false) && !isSymlink
                    let isHidden = (values?.isHidden ?? false) || name.hasPrefix(".")
                    if !showHidden && isHidden { continue }
                    let fileSize = Int64(values?.fileSize ?? 0)
                    let relPath = itemURL.path.hasPrefix(rootPath + "/")
                        ? String(itemURL.path.dropFirst(rootPath.count + 1))
                        : name

                    matches.append(TreeNode(
                        id: itemURL.path,
                        name: name,
                        relativePath: relPath,
                        url: itemURL,
                        isDirectory: isDir,
                        isHidden: isHidden,
                        size: isDir ? 0 : fileSize,
                        modifiedDate: values?.contentModificationDate,
                        children: [],
                        hasLoadedChildren: !isDir
                    ))
                }
            }

            return matches
        }.value
    }

    /// Loads a folder tree recursively up to `maxEntries`.
    public static func load(url: URL, maxEntries: Int = 50_000) async throws -> PeekLoadResult {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                throw FolderReaderError.notADirectory(url)
            }

            let rootName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            var entryCount = 0
            let children = try readChildrenRecursively(
                of: url,
                basePath: "",
                fileManager: fm,
                entryCount: &entryCount,
                maxEntries: maxEntries
            )

            var root = TreeNode(
                id: url.path,
                name: rootName,
                relativePath: "",
                url: url,
                isDirectory: true,
                isHidden: false,
                size: 0,
                modifiedDate: nil,
                children: children,
                hasLoadedChildren: true
            )
            root.sortRecursively()

            let totalSize = root.recursiveSize
            let totalItems = root.totalItemCount
            let summary = PeekSummary(
                kind: .folder,
                title: rootName,
                sourceURL: url,
                itemCount: totalItems,
                totalSize: totalSize,
                compressedSize: nil
            )
            return PeekLoadResult(root: root, summary: summary)
        }.value
    }

    private static func readDirectChildren(
        of directoryURL: URL,
        basePath: String,
        fileManager: FileManager
    ) throws -> [TreeNode] {
        try Task.checkCancellation()
        let contents: [URL]
        do {
            contents = try fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: resourceKeys,
                options: []
            )
        } catch {
            if basePath.isEmpty {
                throw FolderReaderError.unreadable(directoryURL)
            }
            return []
        }

        let keySet = Set(resourceKeys)
        var nodes: [TreeNode] = []
        nodes.reserveCapacity(contents.count)

        for itemURL in contents {
            try Task.checkCancellation()
            let values = try? itemURL.resourceValues(forKeys: keySet)
            let name = itemURL.lastPathComponent
            let isSymlink = values?.isSymbolicLink ?? false
            let isDir = (values?.isDirectory ?? false) && !isSymlink
            let isHidden = (values?.isHidden ?? false) || name.hasPrefix(".")
            let fileSize = Int64(values?.fileSize ?? 0)
            let modifiedDate = values?.contentModificationDate
            let relPath = basePath.isEmpty ? name : "\(basePath)/\(name)"

            nodes.append(TreeNode(
                id: itemURL.path,
                name: name,
                relativePath: relPath,
                url: itemURL,
                isDirectory: isDir,
                isHidden: isHidden,
                size: isDir ? 0 : fileSize,
                compressedSize: nil,
                modifiedDate: modifiedDate,
                children: [],
                hasLoadedChildren: !isDir
            ))
        }
        return nodes
    }

    private static func readChildrenRecursively(
        of directoryURL: URL,
        basePath: String,
        fileManager: FileManager,
        entryCount: inout Int,
        maxEntries: Int
    ) throws -> [TreeNode] {
        try Task.checkCancellation()
        guard entryCount < maxEntries else { return [] }

        let contents: [URL]
        do {
            contents = try fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: resourceKeys,
                options: []
            )
        } catch {
            if basePath.isEmpty {
                throw FolderReaderError.unreadable(directoryURL)
            }
            return []
        }

        let keySet = Set(resourceKeys)
        var nodes: [TreeNode] = []
        nodes.reserveCapacity(contents.count)

        for itemURL in contents {
            try Task.checkCancellation()
            if entryCount >= maxEntries { break }
            entryCount += 1

            let values = try? itemURL.resourceValues(forKeys: keySet)
            let name = itemURL.lastPathComponent
            let isSymlink = values?.isSymbolicLink ?? false
            let isDir = (values?.isDirectory ?? false) && !isSymlink
            let isHidden = (values?.isHidden ?? false) || name.hasPrefix(".")
            let fileSize = Int64(values?.fileSize ?? 0)
            let modifiedDate = values?.contentModificationDate
            let relPath = basePath.isEmpty ? name : "\(basePath)/\(name)"

            var children: [TreeNode] = []
            if isDir {
                children = try readChildrenRecursively(
                    of: itemURL,
                    basePath: relPath,
                    fileManager: fileManager,
                    entryCount: &entryCount,
                    maxEntries: maxEntries
                )
            }

            nodes.append(TreeNode(
                id: itemURL.path,
                name: name,
                relativePath: relPath,
                url: itemURL,
                isDirectory: isDir,
                isHidden: isHidden,
                size: isDir ? 0 : fileSize,
                compressedSize: nil,
                modifiedDate: modifiedDate,
                children: children,
                hasLoadedChildren: true
            ))
        }

        return nodes
    }
}
