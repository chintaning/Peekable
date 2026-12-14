import Foundation

/// Archive reader backed by macOS's built-in `/usr/bin/tar` (bsdtar / libarchive),
/// supporting `.tar.bz2`, `.tbz2`, `.tar.xz`, `.txz`, `.cpio`, `.xar`, `.iso`,
/// and serving as a fallback for unusual `.zip` / `.tar` / `.tar.gz` files.
public enum BsdtarReader {
    private static let tarExecutable = "/usr/bin/tar"

    public static func load(url: URL, format: String) async throws -> PeekLoadResult {
        try await Task.detached(priority: .userInitiated) {
            let output = try runTar(arguments: ["-tvf", url.path])
            let entries = parseVerboseListing(output)
            let compressedSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64)
            var result = TreeBuilder.buildRoot(archiveURL: url, format: format, entries: entries)
            if let compressedSize {
                let s = result.summary
                result = PeekLoadResult(
                    root: result.root,
                    summary: PeekSummary(
                        kind: s.kind,
                        title: s.title,
                        sourceURL: s.sourceURL,
                        itemCount: s.itemCount,
                        totalSize: s.totalSize,
                        compressedSize: compressedSize
                    )
                )
            }
            return result
        }.value
    }

    public static func extractEntry(from url: URL, entryPath: String) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tarExecutable)
        process.arguments = ["-xOf", url.path, entryPath]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? "tar extraction failed"
            throw ArchiveError.decompressionFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    public static func extractAll(from url: URL, to destinationFolder: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            _ = try runTar(arguments: ["-xf", url.path, "-C", destinationFolder.path])
        }.value
    }

    // MARK: - Helpers

    private static func runTar(arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tarExecutable)
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8) ?? "Unable to read archive"
            throw ArchiveError.invalidArchive(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(data: outData, encoding: .utf8) ?? String(decoding: outData, as: UTF8.self)
    }

    /// Parses `bsdtar -tvf` output lines:
    /// `drwxr-xr-x  0 user group       0 Dec 14 22:27 dir/`
    /// `-rw-r--r--  0 user group     123 Dec 14 22:27 dir/file name.txt`
    private static func parseVerboseListing(_ output: String) -> [ArchiveRawEntry] {
        var entries: [ArchiveRawEntry] = []

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            guard !line.isEmpty else { continue }

            // bsdtar format has 8 whitespace-separated columns before the path:
            // 0: perms, 1: links, 2: user, 3: group, 4: size, 5: month, 6: day, 7: time/year, 8...: path
            let parts = splitFirstFields(line, count: 8)
            guard parts.fields.count == 8, let rawPath = parts.remainder else { continue }

            let perms = parts.fields[0]
            let size = Int64(parts.fields[4]) ?? 0
            let isDirectory = perms.hasPrefix("d") || rawPath.hasSuffix("/")
            let isSymlink = perms.hasPrefix("l")

            var cleanPath = rawPath
            if isSymlink, let arrowRange = cleanPath.range(of: " -> ") {
                cleanPath = String(cleanPath[..<arrowRange.lowerBound])
            }

            let location: ArchiveEntryLocation? = isDirectory ? nil : .bsdtar(entryPath: cleanPath)
            entries.append(ArchiveRawEntry(
                path: cleanPath,
                isDirectory: isDirectory,
                size: isDirectory ? 0 : size,
                compressedSize: nil,
                modifiedDate: nil,
                location: location
            ))
        }

        return entries
    }

    private static func splitFirstFields(_ line: String, count: Int) -> (fields: [String], remainder: String?) {
        var fields: [String] = []
        fields.reserveCapacity(count)

        var idx = line.startIndex
        while idx < line.endIndex && fields.count < count {
            while idx < line.endIndex && line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex else { break }
            let start = idx
            while idx < line.endIndex && !line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            fields.append(String(line[start..<idx]))
        }

        while idx < line.endIndex && line[idx].isWhitespace {
            idx = line.index(after: idx)
        }
        let remainder = idx < line.endIndex ? String(line[idx...]) : nil
        return (fields, remainder)
    }
}
