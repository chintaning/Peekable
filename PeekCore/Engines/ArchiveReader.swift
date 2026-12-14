import Foundation

public enum ArchiveFormat: Sendable {
    case zip
    case tar
    case tarGz
    case tarBz2
    case tarXz
    case sevenZip
    case rar
    case bsdtarOther(label: String)

    public static func detect(url: URL) -> ArchiveFormat? {
        detect(filename: url.lastPathComponent)
    }

    public static func detect(filename: String) -> ArchiveFormat? {
        let lowerName = filename.lowercased()
        if lowerName.hasSuffix(".tar.gz") || lowerName.hasSuffix(".tgz") {
            return .tarGz
        }
        if lowerName.hasSuffix(".tar.bz2") || lowerName.hasSuffix(".tbz2") || lowerName.hasSuffix(".tbz") {
            return .tarBz2
        }
        if lowerName.hasSuffix(".tar.xz") || lowerName.hasSuffix(".txz") {
            return .tarXz
        }
        if lowerName.hasSuffix(".tar") {
            return .tar
        }
        for ext in [".zip", ".cbz", ".apk", ".ipa", ".jar", ".war", ".ear", ".xpi", ".epub"] {
            if lowerName.hasSuffix(ext) {
                return .zip
            }
        }
        if lowerName.hasSuffix(".7z") {
            return .sevenZip
        }
        if lowerName.hasSuffix(".rar") {
            return .rar
        }
        if lowerName.hasSuffix(".xar") {
            return .bsdtarOther(label: "XAR")
        }
        if lowerName.hasSuffix(".cpio") {
            return .bsdtarOther(label: "CPIO")
        }
        if lowerName.hasSuffix(".iso") {
            return .bsdtarOther(label: "ISO")
        }
        return nil
    }
}

public enum PeekEngineError: LocalizedError, Sendable {
    case unsupportedType(URL)

    public var errorDescription: String? {
        switch self {
        case .unsupportedType(let url):
            return "Unsupported file or folder type: \(url.lastPathComponent)"
        }
    }
}

/// Unified entry point for reading folders and archives, single-entry extraction, and full extraction.
public enum PeekEngine {
    public static func isSupported(url: URL) -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return true
        }
        return ArchiveFormat.detect(url: url) != nil
    }

    public static func load(url: URL) async throws -> PeekLoadResult {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return try await FolderReader.loadTopLevel(url: url)
        }

        guard let format = ArchiveFormat.detect(url: url) else {
            throw PeekEngineError.unsupportedType(url)
        }

        switch format {
        case .zip:
            do {
                return try await ZipReader.load(url: url)
            } catch {
                // Fallback to bsdtar for unusual ZIPs (e.g., BZip2/LZMA/Deflate64)
                return try await BsdtarReader.load(url: url, format: "ZIP")
            }
        case .tar:
            do {
                return try await TarReader.load(url: url, isGzipped: false)
            } catch {
                return try await BsdtarReader.load(url: url, format: "TAR")
            }
        case .tarGz:
            do {
                return try await TarReader.load(url: url, isGzipped: true)
            } catch {
                return try await BsdtarReader.load(url: url, format: "TAR.GZ")
            }
        case .tarBz2:
            return try await BsdtarReader.load(url: url, format: "TAR.BZ2")
        case .tarXz:
            return try await BsdtarReader.load(url: url, format: "TAR.XZ")
        case .sevenZip:
            return try await SevenZipReader.load(url: url, format: "7Z")
        case .rar:
            return try await SevenZipReader.load(url: url, format: "RAR")
        case .bsdtarOther(let label):
            return try await BsdtarReader.load(url: url, format: label)
        }
    }

    /// Extracts a single archive entry's bytes into memory.
    public static func extractData(for node: TreeNode, from archiveURL: URL) async throws -> Data {
        if let fileURL = node.url {
            return try Data(contentsOf: fileURL)
        }
        guard let location = node.archiveLocation else {
            throw ArchiveError.entryNotFound(node.name)
        }
        let archiveFormat = ArchiveFormat.detect(url: archiveURL)
        return try await Task.detached(priority: .userInitiated) {
            switch location {
            case .zip:
                do {
                    return try ZipReader.extractEntry(from: archiveURL, location: location)
                } catch ArchiveError.unsupportedCompression {
                    return try BsdtarReader.extractEntry(from: archiveURL, entryPath: node.relativePath)
                }
            case .tar:
                return try TarReader.extractEntry(from: archiveURL, location: location)
            case .bsdtar(let entryPath):
                if case .sevenZip = archiveFormat {
                    return try SevenZipReader.extractEntry(from: archiveURL, entryPath: entryPath)
                }
                if case .rar = archiveFormat {
                    return try SevenZipReader.extractEntry(from: archiveURL, entryPath: entryPath)
                }
                return try BsdtarReader.extractEntry(from: archiveURL, entryPath: entryPath)
            }
        }.value
    }

    /// Extracts a single archive entry to `TempCache` and returns its temporary file URL (for opening or drag-out).
    public static func materializeFileURL(for node: TreeNode, from archiveURL: URL) async throws -> URL {
        if let fileURL = node.url {
            return fileURL
        }
        if let cached = await TempCache.shared.cachedURL(forKey: node.id) {
            return cached
        }
        let data = try await extractData(for: node, from: archiveURL)
        return try await TempCache.shared.store(data: data, forKey: node.id, filename: node.name)
    }

    /// Extracts the entire archive into a non-colliding sibling folder and returns the created folder URL.
    public static func extractAll(archiveURL: URL) async throws -> URL {
        guard let format = ArchiveFormat.detect(url: archiveURL) else {
            throw PeekEngineError.unsupportedType(archiveURL)
        }

        let destination = uniqueExtractionFolder(for: archiveURL)
        switch format {
        case .zip:
            do {
                try await ZipReader.extractAll(from: archiveURL, to: destination)
            } catch {
                try await BsdtarReader.extractAll(from: archiveURL, to: destination)
            }
        case .tar:
            try await TarReader.extractAll(from: archiveURL, isGzipped: false, to: destination)
        case .tarGz:
            try await TarReader.extractAll(from: archiveURL, isGzipped: true, to: destination)
        case .tarBz2, .tarXz, .bsdtarOther:
            try await BsdtarReader.extractAll(from: archiveURL, to: destination)
        case .sevenZip, .rar:
            try await SevenZipReader.extractAll(from: archiveURL, to: destination)
        }
        return destination
    }

    private static func uniqueExtractionFolder(for archiveURL: URL) -> URL {
        let parent = archiveURL.deletingLastPathComponent()
        var baseName = archiveURL.lastPathComponent
        let suffixes = [
            ".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz2", ".tbz", ".txz",
            ".tar", ".zip", ".cbz", ".apk", ".ipa", ".jar", ".war", ".ear",
            ".xpi", ".epub", ".7z", ".rar", ".xar", ".cpio", ".iso"
        ]
        for suffix in suffixes {
            if baseName.lowercased().hasSuffix(suffix) {
                baseName = String(baseName.dropLast(suffix.count))
                break
            }
        }
        if baseName.isEmpty { baseName = "Extracted" }

        let fm = FileManager.default
        var candidate = parent.appendingPathComponent(baseName, isDirectory: true)
        var index = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(baseName) \(index)", isDirectory: true)
            index += 1
        }
        return candidate
    }
}
