import Foundation
import XCTest
@testable import PeekCore

final class PeekCoreTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PeekCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func testFolderReaderAndFiltering() async throws {
        let sampleDir = tempRoot.appendingPathComponent("SampleFolder", isDirectory: true)
        let subDir = sampleDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        try "hello world".data(using: .utf8)!.write(to: sampleDir.appendingPathComponent("README.md"))
        try "secret".data(using: .utf8)!.write(to: sampleDir.appendingPathComponent(".env"))
        try "print(1)".data(using: .utf8)!.write(to: subDir.appendingPathComponent("main.py"))

        let result = try await FolderReader.load(url: sampleDir)
        XCTAssertEqual(result.summary.title, "SampleFolder")
        XCTAssertEqual(result.summary.itemCount, 4) // src, README.md, .env, main.py

        // Also verify lazy top-level + on-expand loading
        let topLevel = try await FolderReader.loadTopLevel(url: sampleDir)
        let srcTop = try XCTUnwrap(topLevel.root.children.first { $0.name == "src" })
        XCTAssertFalse(srcTop.hasLoadedChildren)
        let loadedSub = try await FolderReader.loadDirectChildren(of: try XCTUnwrap(srcTop.url), basePath: srcTop.relativePath)
        XCTAssertEqual(loadedSub.map(\.name), ["main.py"])

        // Verify background directory size & deep search
        let srcSize = await FolderReader.computeDirectorySize(url: subDir)
        XCTAssertEqual(srcSize, 8) // "print(1)"
        let deepMatches = await FolderReader.searchDeep(in: sampleDir, query: "main.py", showHidden: false)
        XCTAssertEqual(deepMatches.map(\.name), ["main.py"])

        let visibleNoHidden = result.root.filtered(query: "", showHidden: false)
        XCTAssertEqual(visibleNoHidden.map(\.name), ["src", "README.md"])

        let visibleWithHidden = result.root.filtered(query: "", showHidden: true)
        XCTAssertEqual(visibleWithHidden.map(\.name), ["src", ".env", "README.md"])

        let searchPy = result.root.filtered(query: "main.py", showHidden: false)
        XCTAssertEqual(searchPy.count, 1)
        XCTAssertEqual(searchPy.first?.name, "src")
        XCTAssertEqual(searchPy.first?.children.first?.name, "main.py")
    }

    func testZipListingSingleExtractionAndExtractAll() async throws {
        let contentDir = tempRoot.appendingPathComponent("ZipSource", isDirectory: true)
        let nestedDir = contentDir.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        let readmeText = "# Peekable ZIP Test\nHello from inside a zip!"
        let jsonText = "{\"ok\": true}"
        try readmeText.data(using: .utf8)!.write(to: contentDir.appendingPathComponent("README.md"))
        try jsonText.data(using: .utf8)!.write(to: nestedDir.appendingPathComponent("config.json"))

        let zipURL = tempRoot.appendingPathComponent("test.zip")
        try runProcess("/usr/bin/zip", arguments: ["-r", zipURL.path, "README.md", "docs"], cwd: contentDir)

        let loaded = try await PeekEngine.load(url: zipURL)
        if case .archive(let format) = loaded.summary.kind {
            XCTAssertEqual(format, "ZIP")
        } else {
            XCTFail("Expected archive summary")
        }

        let docsNode = try XCTUnwrap(loaded.root.children.first { $0.name == "docs" })
        let jsonNode = try XCTUnwrap(docsNode.children.first { $0.name == "config.json" })
        let extractedData = try await PeekEngine.extractData(for: jsonNode, from: zipURL)
        XCTAssertEqual(String(data: extractedData, encoding: .utf8), jsonText)

        let extractedFolder = try await PeekEngine.extractAll(archiveURL: zipURL)
        let extractedReadme = try String(
            contentsOf: extractedFolder.appendingPathComponent("README.md"),
            encoding: .utf8
        )
        XCTAssertEqual(extractedReadme, readmeText)
    }

    func testTarAndTarGzListingAndExtraction() async throws {
        let contentDir = tempRoot.appendingPathComponent("TarSource", isDirectory: true)
        let nestedDir = contentDir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        let fileContent = "Swift + TAR + GZIP works cleanly!"
        try fileContent.data(using: .utf8)!.write(to: nestedDir.appendingPathComponent("hello.txt"))

        let tarURL = tempRoot.appendingPathComponent("bundle.tar")
        try runProcess("/usr/bin/tar", arguments: ["-cf", tarURL.path, "nested"], cwd: contentDir)

        let tgzURL = tempRoot.appendingPathComponent("bundle.tar.gz")
        try runProcess("/usr/bin/tar", arguments: ["-czf", tgzURL.path, "nested"], cwd: contentDir)

        for (archiveURL, expectedFormat) in [(tarURL, "TAR"), (tgzURL, "TAR.GZ")] {
            let loaded = try await PeekEngine.load(url: archiveURL)
            if case .archive(let format) = loaded.summary.kind {
                XCTAssertEqual(format, expectedFormat)
            } else {
                XCTFail("Expected archive summary for \(expectedFormat)")
            }

            let nestedNode = try XCTUnwrap(loaded.root.children.first { $0.name == "nested" })
            let txtNode = try XCTUnwrap(nestedNode.children.first { $0.name == "hello.txt" })
            let data = try await PeekEngine.extractData(for: txtNode, from: archiveURL)
            XCTAssertEqual(String(data: data, encoding: .utf8), fileContent)

            let extractedFolder = try await PeekEngine.extractAll(archiveURL: archiveURL)
            let extractedText = try String(
                contentsOf: extractedFolder.appendingPathComponent("nested/hello.txt"),
                encoding: .utf8
            )
            XCTAssertEqual(extractedText, fileContent)
        }
    }

    func testTarXzAndTarBz2ViaBsdtar() async throws {
        let contentDir = tempRoot.appendingPathComponent("BsdtarSource", isDirectory: true)
        try FileManager.default.createDirectory(at: contentDir, withIntermediateDirectories: true)
        let payload = "bsdtar xz & bz2 payload"
        try payload.data(using: .utf8)!.write(to: contentDir.appendingPathComponent("note.txt"))

        let xzURL = tempRoot.appendingPathComponent("archive.tar.xz")
        try runProcess("/usr/bin/tar", arguments: ["-cJf", xzURL.path, "note.txt"], cwd: contentDir)

        let bz2URL = tempRoot.appendingPathComponent("archive.tar.bz2")
        try runProcess("/usr/bin/tar", arguments: ["-cjf", bz2URL.path, "note.txt"], cwd: contentDir)

        for (archiveURL, expectedFormat) in [(xzURL, "TAR.XZ"), (bz2URL, "TAR.BZ2")] {
            let loaded = try await PeekEngine.load(url: archiveURL)
            if case .archive(let format) = loaded.summary.kind {
                XCTAssertEqual(format, expectedFormat)
            } else {
                XCTFail("Expected archive summary for \(expectedFormat)")
            }
            let noteNode = try XCTUnwrap(loaded.root.children.first { $0.name == "note.txt" })
            let data = try await PeekEngine.extractData(for: noteNode, from: archiveURL)
            XCTAssertEqual(String(data: data, encoding: .utf8), payload)
        }
    }

    func testTempCacheStoreAndClear() async throws {
        let cache = TempCache(directoryName: "PeekCoreTestsCache-\(UUID().uuidString)")
        let data = Data("cached-bytes".utf8)
        let url = try await cache.store(data: data, forKey: "key1", filename: "sample.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let hit = await cache.cachedURL(forKey: "key1")
        XCTAssertEqual(hit, url)

        await cache.clearAll()
        let afterClear = await cache.cachedURL(forKey: "key1")
        XCTAssertNil(afterClear)
    }

    private func runProcess(_ launchPath: String, arguments: [String], cwd: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "Command failed: \(launchPath) \(arguments)")
    }
}
