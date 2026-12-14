import Foundation
import zlib

public enum ArchiveError: LocalizedError, Sendable {
    case invalidArchive(String)
    case entryNotFound(String)
    case unsupportedCompression(UInt16)
    case encryptedEntry(String)
    case decompressionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail):
            return "Invalid archive: \(detail)"
        case .entryNotFound(let name):
            return "Entry not found in archive: \(name)"
        case .unsupportedCompression(let method):
            return "Unsupported compression method (\(method))"
        case .encryptedEntry(let name):
            return "Encrypted entry cannot be previewed: \(name)"
        case .decompressionFailed(let detail):
            return "Decompression failed: \(detail)"
        }
    }
}

/// Zero-dependency ZIP reader using FileHandle + zlib for O(TOC) listing and on-demand single-entry extraction.
public enum ZipReader {
    private static let eocdSignature: UInt32 = 0x0605_4B50
    private static let zip64EocdLocatorSignature: UInt32 = 0x0706_4B50
    private static let zip64EocdSignature: UInt32 = 0x0606_4B50
    private static let centralDirSignature: UInt32 = 0x0201_4B50
    private static let localHeaderSignature: UInt32 = 0x0403_4B50

    public static func load(url: URL) async throws -> PeekLoadResult {
        try await Task.detached(priority: .userInitiated) {
            let entries = try readCentralDirectory(url: url)
            return TreeBuilder.buildRoot(archiveURL: url, format: "ZIP", entries: entries)
        }.value
    }

    public static func extractEntry(from url: URL, location: ArchiveEntryLocation) throws -> Data {
        guard case let .zip(localHeaderOffset, method, compressedSize, uncompressedSize, _) = location else {
            throw ArchiveError.invalidArchive("Mismatched entry location for ZIP")
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        try handle.seek(toOffset: localHeaderOffset)
        guard let headerData = try handle.read(upToCount: 30), headerData.count == 30 else {
            throw ArchiveError.invalidArchive("Truncated local file header")
        }
        guard headerData.readUInt32LE(at: 0) == localHeaderSignature else {
            throw ArchiveError.invalidArchive("Invalid local file header signature")
        }

        let flags = headerData.readUInt16LE(at: 6)
        if (flags & 0x0001) != 0 {
            throw ArchiveError.encryptedEntry("Password-protected ZIP entries are not supported")
        }

        let nameLength = Int(headerData.readUInt16LE(at: 26))
        let extraLength = Int(headerData.readUInt16LE(at: 28))
        let dataOffset = localHeaderOffset + 30 + UInt64(nameLength) + UInt64(extraLength)

        try handle.seek(toOffset: dataOffset)
        let compressedData = try readExact(from: handle, count: Int(compressedSize))

        switch method {
        case 0:
            return compressedData
        case 8:
            return try inflateDeflate(compressedData, expectedSize: Int(uncompressedSize))
        default:
            throw ArchiveError.unsupportedCompression(method)
        }
    }

    public static func extractAll(from url: URL, to destinationFolder: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let entries = try readCentralDirectory(url: url)
            let fm = FileManager.default
            try fm.createDirectory(at: destinationFolder, withIntermediateDirectories: true)

            for entry in entries {
                try Task.checkCancellation()
                guard let destURL = TreeBuilder.safeDestinationURL(in: destinationFolder, relativePath: entry.path) else {
                    continue
                }
                if entry.isDirectory {
                    try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                } else if let loc = entry.location {
                    let parent = destURL.deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    let data = try extractEntry(from: url, location: loc)
                    try data.write(to: destURL, options: .atomic)
                }
            }
        }.value
    }

    // MARK: - Central Directory Parsing

    private static func readCentralDirectory(url: URL) throws -> [ArchiveRawEntry] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else {
            throw ArchiveError.invalidArchive("File too small to be a ZIP archive")
        }

        let tailSize = min(fileSize, UInt64(65_557))
        let tailOffset = fileSize - tailSize
        try handle.seek(toOffset: tailOffset)
        guard let tailData = try handle.read(upToCount: Int(tailSize)) else {
            throw ArchiveError.invalidArchive("Unable to read end of ZIP file")
        }

        guard let eocdRelativeOffset = findEOCDOffset(in: tailData) else {
            throw ArchiveError.invalidArchive("End of central directory not found")
        }

        var totalEntries = UInt64(tailData.readUInt16LE(at: eocdRelativeOffset + 10))
        var centralDirSize = UInt64(tailData.readUInt32LE(at: eocdRelativeOffset + 12))
        var centralDirOffset = UInt64(tailData.readUInt32LE(at: eocdRelativeOffset + 16))

        // Handle ZIP64 if sentinel values are present
        if totalEntries == 0xFFFF || centralDirSize == 0xFFFF_FFFF || centralDirOffset == 0xFFFF_FFFF {
            let eocdAbsoluteOffset = tailOffset + UInt64(eocdRelativeOffset)
            if eocdAbsoluteOffset >= 20 {
                try handle.seek(toOffset: eocdAbsoluteOffset - 20)
                if let locator = try handle.read(upToCount: 20),
                   locator.count == 20,
                   locator.readUInt32LE(at: 0) == zip64EocdLocatorSignature {
                    let zip64EocdOffset = locator.readUInt64LE(at: 8)
                    try handle.seek(toOffset: zip64EocdOffset)
                    if let z64 = try handle.read(upToCount: 56),
                       z64.count == 56,
                       z64.readUInt32LE(at: 0) == zip64EocdSignature {
                        totalEntries = z64.readUInt64LE(at: 32)
                        centralDirSize = z64.readUInt64LE(at: 40)
                        centralDirOffset = z64.readUInt64LE(at: 48)
                    }
                }
            }
        }

        try handle.seek(toOffset: centralDirOffset)
        let cdData = try readExact(from: handle, count: Int(centralDirSize))

        var entries: [ArchiveRawEntry] = []
        entries.reserveCapacity(Int(min(totalEntries, 100_000)))

        var cursor = 0
        while cursor + 46 <= cdData.count {
            try Task.checkCancellation()
            guard cdData.readUInt32LE(at: cursor) == centralDirSignature else {
                break
            }

            let flags = cdData.readUInt16LE(at: cursor + 8)
            let method = cdData.readUInt16LE(at: cursor + 10)
            let dosTime = cdData.readUInt16LE(at: cursor + 12)
            let dosDate = cdData.readUInt16LE(at: cursor + 14)
            let crc32 = cdData.readUInt32LE(at: cursor + 16)
            var compressedSize = UInt64(cdData.readUInt32LE(at: cursor + 20))
            var uncompressedSize = UInt64(cdData.readUInt32LE(at: cursor + 24))
            let nameLength = Int(cdData.readUInt16LE(at: cursor + 28))
            let extraLength = Int(cdData.readUInt16LE(at: cursor + 30))
            let commentLength = Int(cdData.readUInt16LE(at: cursor + 32))
            let externalAttrs = cdData.readUInt32LE(at: cursor + 38)
            var localHeaderOffset = UInt64(cdData.readUInt32LE(at: cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLength
            let nextRecord = extraStart + extraLength + commentLength
            guard nextRecord <= cdData.count else { break }

            let nameData = cdData.subdata(in: nameStart..<extraStart)
            let isUTF8 = (flags & 0x0800) != 0
            let rawPath = String(data: nameData, encoding: isUTF8 ? .utf8 : .isoLatin1)
                ?? String(decoding: nameData, as: UTF8.self)

            // Parse ZIP64 extra field if needed
            if extraLength > 0 && (compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF || localHeaderOffset == 0xFFFF_FFFF) {
                parseZip64Extra(
                    in: cdData,
                    range: extraStart..<(extraStart + extraLength),
                    uncompressedSize: &uncompressedSize,
                    compressedSize: &compressedSize,
                    localHeaderOffset: &localHeaderOffset
                )
            }

            let isDirByName = rawPath.hasSuffix("/")
            let isDirByUnixMode = ((externalAttrs >> 16) & 0xF000) == 0x4000
            let isDirByDosAttr = (externalAttrs & 0x10) != 0 && uncompressedSize == 0 && isDirByName
            let isDirectory = isDirByName || isDirByUnixMode || isDirByDosAttr

            let modifiedDate = dosDateTimeToDate(date: dosDate, time: dosTime)
            let location: ArchiveEntryLocation? = isDirectory ? nil : .zip(
                localHeaderOffset: localHeaderOffset,
                compressionMethod: method,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                crc32: crc32
            )

            entries.append(ArchiveRawEntry(
                path: rawPath,
                isDirectory: isDirectory,
                size: Int64(uncompressedSize),
                compressedSize: Int64(compressedSize),
                modifiedDate: modifiedDate,
                location: location
            ))

            cursor = nextRecord
        }

        return entries
    }

    private static func findEOCDOffset(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        for offset in stride(from: data.count - 22, through: 0, by: -1) {
            if data.readUInt32LE(at: offset) == eocdSignature {
                let commentLength = Int(data.readUInt16LE(at: offset + 20))
                if offset + 22 + commentLength == data.count {
                    return offset
                }
            }
        }
        return nil
    }

    private static func parseZip64Extra(
        in data: Data,
        range: Range<Int>,
        uncompressedSize: inout UInt64,
        compressedSize: inout UInt64,
        localHeaderOffset: inout UInt64
    ) {
        var pos = range.lowerBound
        while pos + 4 <= range.upperBound {
            let headerID = data.readUInt16LE(at: pos)
            let fieldSize = Int(data.readUInt16LE(at: pos + 2))
            let fieldStart = pos + 4
            let fieldEnd = fieldStart + fieldSize
            guard fieldEnd <= range.upperBound else { break }

            if headerID == 0x0001 {
                var fPos = fieldStart
                if uncompressedSize == 0xFFFF_FFFF && fPos + 8 <= fieldEnd {
                    uncompressedSize = data.readUInt64LE(at: fPos)
                    fPos += 8
                }
                if compressedSize == 0xFFFF_FFFF && fPos + 8 <= fieldEnd {
                    compressedSize = data.readUInt64LE(at: fPos)
                    fPos += 8
                }
                if localHeaderOffset == 0xFFFF_FFFF && fPos + 8 <= fieldEnd {
                    localHeaderOffset = data.readUInt64LE(at: fPos)
                }
                return
            }
            pos = fieldEnd
        }
    }

    // MARK: - Deflate Decompression (zlib)

    private static func inflateDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        if compressed.isEmpty { return Data() }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            -MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ArchiveError.decompressionFailed("inflateInit2_ failed (\(initStatus))")
        }
        defer { inflateEnd(&stream) }

        var output = Data(capacity: max(expectedSize, compressed.count * 2))
        let chunkSize = 65_536
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { buffer.deallocate() }

        var status: Int32 = Z_OK
        try compressed.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: basePtr)
            stream.avail_in = uInt(compressed.count)

            repeat {
                stream.next_out = buffer
                stream.avail_out = uInt(chunkSize)
                status = inflate(&stream, Z_NO_FLUSH)

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(buffer, count: produced)
                }

                if status == Z_STREAM_ERROR || status == Z_DATA_ERROR || status == Z_MEM_ERROR {
                    throw ArchiveError.decompressionFailed("zlib inflate error (\(status))")
                }
            } while status != Z_STREAM_END && stream.avail_in > 0
        }

        return output
    }

    private static func readExact(from handle: FileHandle, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var result = Data(capacity: count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw ArchiveError.invalidArchive("Unexpected end of file")
            }
            result.append(chunk)
        }
        return result
    }

    private static func dosDateTimeToDate(date: UInt16, time: UInt16) -> Date? {
        let day = Int(date & 0x1F)
        let month = Int((date >> 5) & 0x0F)
        let year = Int((date >> 9) & 0x7F) + 1980
        let second = Int((time & 0x1F) * 2)
        let minute = Int((time >> 5) & 0x3F)
        let hour = Int((time >> 11) & 0x1F)

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return Calendar.current.date(from: components)
    }
}

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        let low = UInt64(readUInt32LE(at: offset))
        let high = UInt64(readUInt32LE(at: offset + 4))
        return low | (high << 32)
    }
}
