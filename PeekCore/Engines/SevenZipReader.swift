import Foundation

/// Optional reader for `.7z` and `.rar` archives using installed `7zz`, `7z`, or `unar` CLI tools.
public enum SevenZipReader {
    private static let candidateTools = [
        "/opt/homebrew/bin/7zz",
        "/usr/local/bin/7zz",
        "/opt/homebrew/bin/7z",
        "/usr/local/bin/7z",
        "/opt/homebrew/bin/unar",
        "/usr/local/bin/unar"
    ]

    public static var availableToolURL: URL? {
        for path in candidateTools {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    public static func load(url: URL, format: String) async throws -> PeekLoadResult {
        try await Task.detached(priority: .userInitiated) {
            guard let tool = availableToolURL else {
                throw ArchiveError.invalidArchive(
                    "Install 7zip (`brew install 7zip`) or unar (`brew install unar`) to peek \(format) archives."
                )
            }

            let entries: [ArchiveRawEntry]
            if tool.lastPathComponent == "unar" {
                let lsar = tool.deletingLastPathComponent().appendingPathComponent("lsar")
                guard FileManager.default.isExecutableFile(atPath: lsar.path) else {
                    throw ArchiveError.invalidArchive("`lsar` not found alongside `unar`.")
                }
                let output = try runProcess(lsar, arguments: ["-l", url.path])
                entries = parseLsarListing(output)
            } else {
                let output = try runProcess(tool, arguments: ["l", "-slt", url.path])
                entries = parse7zSltListing(output)
            }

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
        guard let tool = availableToolURL else {
            throw ArchiveError.invalidArchive("No 7z or unar tool installed")
        }

        if tool.lastPathComponent == "unar" {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PeekableUnar-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            _ = try runProcess(tool, arguments: ["-o", tempDir.path, url.path, entryPath])
            let target = tempDir.appendingPathComponent(entryPath)
            return try Data(contentsOf: target)
        } else {
            let process = Process()
            process.executableURL = tool
            process.arguments = ["x", "-so", url.path, entryPath]
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "Extraction failed"
                throw ArchiveError.decompressionFailed(err)
            }
            return data
        }
    }

    public static func extractAll(from url: URL, to destinationFolder: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            guard let tool = availableToolURL else {
                throw ArchiveError.invalidArchive("No 7z or unar tool installed")
            }
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            if tool.lastPathComponent == "unar" {
                _ = try runProcess(tool, arguments: ["-o", destinationFolder.path, url.path])
            } else {
                _ = try runProcess(tool, arguments: ["x", "-y", "-o\(destinationFolder.path)", url.path])
            }
        }.value
    }

    // MARK: - Parsers

    private static func parse7zSltListing(_ output: String) -> [ArchiveRawEntry] {
        var entries: [ArchiveRawEntry] = []
        var path: String?
        var size: Int64 = 0
        var packedSize: Int64?
        var isFolder = false
        var inBody = false

        func flush() {
            if let p = path, !p.isEmpty {
                entries.append(ArchiveRawEntry(
                    path: p,
                    isDirectory: isFolder,
                    size: isFolder ? 0 : size,
                    compressedSize: isFolder ? nil : packedSize,
                    modifiedDate: nil,
                    location: isFolder ? nil : .bsdtar(entryPath: p)
                ))
            }
            path = nil
            size = 0
            packedSize = nil
            isFolder = false
        }

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line == "----------" {
                inBody = true
                continue
            }
            guard inBody else { continue }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flush()
                continue
            }
            if line.hasPrefix("Path = ") {
                path = String(line.dropFirst(7))
            } else if line.hasPrefix("Size = ") {
                size = Int64(line.dropFirst(7)) ?? 0
            } else if line.hasPrefix("Packed Size = ") {
                packedSize = Int64(line.dropFirst(14))
            } else if line.hasPrefix("Folder = +") {
                isFolder = true
            } else if line.hasPrefix("Attributes = "), line.contains("D") {
                isFolder = true
            }
        }
        flush()
        return entries
    }

    private static func parseLsarListing(_ output: String) -> [ArchiveRawEntry] {
        var entries: [ArchiveRawEntry] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.hasSuffix(":") || line.hasPrefix(" ") { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let isDir = trimmed.hasSuffix("/")
            entries.append(ArchiveRawEntry(
                path: trimmed,
                isDirectory: isDir,
                size: 0,
                compressedSize: nil,
                modifiedDate: nil,
                location: isDir ? nil : .bsdtar(entryPath: trimmed)
            ))
        }
        return entries
    }

    private static func runProcess(_ executable: URL, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = executable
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
            let errText = String(data: errData, encoding: .utf8) ?? "Process failed"
            throw ArchiveError.invalidArchive(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(data: outData, encoding: .utf8) ?? String(decoding: outData, as: UTF8.self)
    }
}
