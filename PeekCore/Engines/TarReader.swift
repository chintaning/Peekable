import Foundation
import zlib

/// Zero-dependency TAR / TAR.GZ / TGZ reader using FileHandle + zlib's gzopen/gzread.
public enum TarReader {
    private static let blockSize = 512

    public static func load(url: URL, isGzipped: Bool) async throws -> PeekLoadResult {
        try await Task.detached(priority: .userInitiated) {
            let compressedFileSize: Int64? = isGzipped
                ? (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64)
                : nil
            let entries = try scanTOC(url: url, isGzipped: isGzipped)
            let format = isGzipped ? "TAR.GZ" : "TAR"
            var result = TreeBuilder.buildRoot(archiveURL: url, format: format, entries: entries)
            if isGzipped, let compressedFileSize {
                let s = result.summary
                result = PeekLoadResult(
                    root: result.root,
                    summary: PeekSummary(
                        kind: s.kind,
                        title: s.title,
                        sourceURL: s.sourceURL,
                        itemCount: s.itemCount,
                        totalSize: s.totalSize,
                        compressedSize: compressedFileSize
                    )
                )
            }
            return result
        }.value
    }

    public static func extractEntry(from url: URL, location: ArchiveEntryLocation) throws -> Data {
        guard case let .tar(dataOffset, size, isGzipped) = location else {
            throw ArchiveError.invalidArchive("Mismatched entry location for TAR")
        }

        if !isGzipped {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: dataOffset)
            return try readExact(from: handle, count: Int(size))
        }

        guard let gz = gzopen(url.path, "rb") else {
            throw ArchiveError.invalidArchive("Unable to open gzipped tar archive")
        }
        defer { gzclose(gz) }

        try skipBytes(gz: gz, count: dataOffset)
        return try readExact(gz: gz, count: Int(size))
    }

    public static func extractAll(from url: URL, isGzipped: Bool, to destinationFolder: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: destinationFolder, withIntermediateDirectories: true)

            let reader = try TarStreamReader(url: url, isGzipped: isGzipped)
            defer { reader.close() }

            var gnuLongName: String?
            var paxPath: String?
            var paxSize: UInt64?

            while let header = try reader.readBlock() {
                try Task.checkCancellation()
                if header.allSatisfy({ $0 == 0 }) {
                    break
                }

                let typeFlag = header[156]
                let rawSize = parseTarSize(header: header)
                let entrySize = paxSize ?? rawSize
                let paddedSize = ((entrySize + 511) / 512) * 512

                if typeFlag == UInt8(ascii: "L") {
                    let nameData = try reader.readExact(count: Int(entrySize))
                    try reader.skip(count: paddedSize - entrySize)
                    gnuLongName = String(data: nameData, encoding: .utf8)?
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                    continue
                }

                if typeFlag == UInt8(ascii: "x") || typeFlag == UInt8(ascii: "g") {
                    let paxData = try reader.readExact(count: Int(entrySize))
                    try reader.skip(count: paddedSize - entrySize)
                    if typeFlag == UInt8(ascii: "x") {
                        let parsed = parsePAXHeaders(paxData)
                        paxPath = parsed.path
                        paxSize = parsed.size
                    }
                    continue
                }

                let name = paxPath ?? gnuLongName ?? parseTarName(header: header)
                gnuLongName = nil
                paxPath = nil
                paxSize = nil

                let isDir = typeFlag == UInt8(ascii: "5") || name.hasSuffix("/")
                let isRegular = typeFlag == 0 || typeFlag == UInt8(ascii: "0")

                if let destURL = TreeBuilder.safeDestinationURL(in: destinationFolder, relativePath: name) {
                    if isDir {
                        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                        try reader.skip(count: paddedSize)
                    } else if isRegular {
                        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let fileData = try reader.readExact(count: Int(entrySize))
                        try reader.skip(count: paddedSize - entrySize)
                        try fileData.write(to: destURL, options: .atomic)
                    } else {
                        try reader.skip(count: paddedSize)
                    }
                } else {
                    try reader.skip(count: paddedSize)
                }
            }
        }.value
    }

    // MARK: - TOC Scanner

    private static func scanTOC(url: URL, isGzipped: Bool) throws -> [ArchiveRawEntry] {
        let reader = try TarStreamReader(url: url, isGzipped: isGzipped)
        defer { reader.close() }

        var entries: [ArchiveRawEntry] = []
        var gnuLongName: String?
        var paxPath: String?
        var paxSize: UInt64?

        while let header = try reader.readBlock() {
            try Task.checkCancellation()
            if header.allSatisfy({ $0 == 0 }) {
                break
            }

            let typeFlag = header[156]
            let rawSize = parseTarSize(header: header)
            let entrySize = paxSize ?? rawSize
            let paddedSize = ((entrySize + 511) / 512) * 512

            if typeFlag == UInt8(ascii: "L") {
                let nameData = try reader.readExact(count: Int(entrySize))
                try reader.skip(count: paddedSize - entrySize)
                gnuLongName = String(data: nameData, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                continue
            }

            if typeFlag == UInt8(ascii: "x") || typeFlag == UInt8(ascii: "g") {
                let paxData = try reader.readExact(count: Int(entrySize))
                try reader.skip(count: paddedSize - entrySize)
                if typeFlag == UInt8(ascii: "x") {
                    let parsed = parsePAXHeaders(paxData)
                    paxPath = parsed.path
                    paxSize = parsed.size
                }
                continue
            }

            let name = paxPath ?? gnuLongName ?? parseTarName(header: header)
            gnuLongName = nil
            paxPath = nil
            paxSize = nil

            let mtime = parseOctal(header: header, offset: 136, length: 12)
            let modifiedDate = mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(mtime)) : nil
            let isDir = typeFlag == UInt8(ascii: "5") || name.hasSuffix("/")
            let isRegular = typeFlag == 0 || typeFlag == UInt8(ascii: "0")

            let dataOffset = reader.currentOffset
            try reader.skip(count: paddedSize)

            guard isDir || isRegular else { continue }

            let location: ArchiveEntryLocation? = isDir ? nil : .tar(
                dataOffset: dataOffset,
                size: entrySize,
                isGzipped: isGzipped
            )

            entries.append(ArchiveRawEntry(
                path: name,
                isDirectory: isDir,
                size: Int64(entrySize),
                compressedSize: nil,
                modifiedDate: modifiedDate,
                location: location
            ))
        }

        return entries
    }

    // MARK: - TAR Header Parsing

    private static func parseTarName(header: Data) -> String {
        let namePart = header.readCString(at: 0, maxLength: 100)
        let prefixPart = header.readCString(at: 345, maxLength: 155)
        if prefixPart.isEmpty {
            return namePart
        }
        return "\(prefixPart)/\(namePart)"
    }

    private static func parseTarSize(header: Data) -> UInt64 {
        // GNU base-256 binary encoding if high bit is set
        if (header[124] & 0x80) != 0 {
            var value: UInt64 = UInt64(header[124] & 0x7F)
            for i in 125..<136 {
                value = (value << 8) | UInt64(header[i])
            }
            return value
        }
        return parseOctal(header: header, offset: 124, length: 12)
    }

    private static func parseOctal(header: Data, offset: Int, length: Int) -> UInt64 {
        let slice = header.subdata(in: offset..<(offset + length))
        let str = String(decoding: slice, as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: " \0\r\n"))
        return UInt64(str, radix: 8) ?? 0
    }

    private static func parsePAXHeaders(_ data: Data) -> (path: String?, size: UInt64?) {
        guard let text = String(data: data, encoding: .utf8) else { return (nil, nil) }
        var path: String?
        var size: UInt64?
        for line in text.split(separator: "\n") {
            guard let spaceIdx = line.firstIndex(of: " ") else { continue }
            let rest = line[line.index(after: spaceIdx)...]
            if rest.hasPrefix("path=") {
                path = String(rest.dropFirst(5))
            } else if rest.hasPrefix("size="), let val = UInt64(rest.dropFirst(5)) {
                size = val
            }
        }
        return (path, size)
    }

    // MARK: - Low-level Stream Helpers

    private static func readExact(from handle: FileHandle, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var result = Data(capacity: count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw ArchiveError.invalidArchive("Unexpected end of TAR file")
            }
            result.append(chunk)
        }
        return result
    }

    private static func readExact(gz: gzFile, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var result = Data(count: count)
        let bytesRead = result.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return -1 }
            var total = 0
            while total < count {
                let toRead = UInt32(min(count - total, 1_048_576))
                let n = Int(gzread(gz, base.advanced(by: total), toRead))
                if n <= 0 { break }
                total += n
            }
            return total
        }
        guard bytesRead == count else {
            throw ArchiveError.decompressionFailed("Unexpected end of gzip stream")
        }
        return result
    }

    private static func skipBytes(gz: gzFile, count: UInt64) throws {
        if count == 0 { return }
        let chunkSize = 65_536
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 1)
        defer { buffer.deallocate() }
        var remaining = count
        while remaining > 0 {
            let toRead = UInt32(min(remaining, UInt64(chunkSize)))
            let n = gzread(gz, buffer, toRead)
            if n <= 0 {
                throw ArchiveError.decompressionFailed("Failed while seeking in gzip stream")
            }
            remaining -= UInt64(n)
        }
    }
}

private final class TarStreamReader {
    private let handle: FileHandle?
    private let gz: gzFile?
    private(set) var currentOffset: UInt64 = 0

    init(url: URL, isGzipped: Bool) throws {
        if isGzipped {
            guard let opened = gzopen(url.path, "rb") else {
                throw ArchiveError.invalidArchive("Unable to open gzipped archive")
            }
            self.gz = opened
            self.handle = nil
        } else {
            self.handle = try FileHandle(forReadingFrom: url)
            self.gz = nil
        }
    }

    func close() {
        try? handle?.close()
        if let gz {
            gzclose(gz)
        }
    }

    func readBlock() throws -> Data? {
        if let handle {
            guard let data = try handle.read(upToCount: 512), !data.isEmpty else {
                return nil
            }
            guard data.count == 512 else { return nil }
            currentOffset += 512
            return data
        } else if let gz {
            var data = Data(count: 512)
            let readCount = data.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return 0 }
                var total = 0
                while total < 512 {
                    let n = Int(gzread(gz, base.advanced(by: total), UInt32(512 - total)))
                    if n <= 0 { break }
                    total += n
                }
                return total
            }
            if readCount < 512 { return nil }
            currentOffset += 512
            return data
        }
        return nil
    }

    func readExact(count: Int) throws -> Data {
        if count == 0 { return Data() }
        if let handle {
            var result = Data(capacity: count)
            while result.count < count {
                guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                    throw ArchiveError.invalidArchive("Unexpected end of TAR file")
                }
                result.append(chunk)
            }
            currentOffset += UInt64(count)
            return result
        } else if let gz {
            var result = Data(count: count)
            let readCount = result.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return 0 }
                var total = 0
                while total < count {
                    let n = Int(gzread(gz, base.advanced(by: total), UInt32(min(count - total, 1_048_576))))
                    if n <= 0 { break }
                    total += n
                }
                return total
            }
            guard readCount == count else {
                throw ArchiveError.decompressionFailed("Unexpected end of gzip TAR stream")
            }
            currentOffset += UInt64(count)
            return result
        }
        return Data()
    }

    func skip(count: UInt64) throws {
        if count == 0 { return }
        if let handle {
            try handle.seek(toOffset: currentOffset + count)
            currentOffset += count
        } else if let gz {
            let chunkSize = 65_536
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 1)
            defer { buffer.deallocate() }
            var remaining = count
            while remaining > 0 {
                let n = gzread(gz, buffer, UInt32(min(remaining, UInt64(chunkSize))))
                if n <= 0 { break }
                remaining -= UInt64(n)
                currentOffset += UInt64(n)
            }
        }
    }
}

private extension Data {
    func readCString(at offset: Int, maxLength: Int) -> String {
        let end = Swift.min(count, offset + maxLength)
        guard offset < end else { return "" }
        let slice = self[offset..<end]
        let trimmed = slice.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }
}
