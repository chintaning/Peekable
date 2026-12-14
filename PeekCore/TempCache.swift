import Foundation

/// Manages temporary extracted files from archives for previewing and drag-out,
/// cleaning up automatically when the panel closes or the app quits.
public actor TempCache {
    public static let shared = TempCache()

    private let rootDirectory: URL
    private var cachedFiles: [String: URL] = [:]

    public init(directoryName: String = "PeekableTempCache") {
        let base = FileManager.default.temporaryDirectory
        self.rootDirectory = base.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Returns a cached file URL for `key`, or writes `data` to a unique temp file preserving `filename`.
    public func store(data: Data, forKey key: String, filename: String) throws -> URL {
        if let existing = cachedFiles[key], FileManager.default.fileExists(atPath: existing.path) {
            return existing
        }

        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)

        let safeName = (filename as NSString).lastPathComponent
        let subfolder = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)

        let destination = subfolder.appendingPathComponent(safeName.isEmpty ? "item" : safeName)
        try data.write(to: destination, options: .atomic)
        cachedFiles[key] = destination
        return destination
    }

    /// Returns an existing cached URL if present on disk.
    public func cachedURL(forKey key: String) -> URL? {
        guard let url = cachedFiles[key], FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    /// Removes all temporary files created by this cache instance.
    public func clearAll() {
        cachedFiles.removeAll()
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}
