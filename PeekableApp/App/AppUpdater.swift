import AppKit
import Combine
import Foundation

struct AppReleaseInfo: Equatable, Sendable {
    let version: String
    let tagName: String
    let releaseNotes: String
    let downloadURL: URL
    let assetName: String
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case available(AppReleaseInfo)
    case downloading(progress: Double)
    case installing
    case failed(String)
}

@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/chintaning/Peekable/releases/latest")!

    @Published var state: UpdateState = .idle

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.2"
    }

    private init() {}

    func checkForUpdates(silent: Bool = false) {
        if case .downloading = state { return }
        if case .installing = state { return }

        if !silent {
            state = .checking
        }

        Task {
            do {
                var request = URLRequest(url: Self.latestReleaseAPI)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("Peekable/\(currentVersion)", forHTTPHeaderField: "User-Agent")
                request.timeoutInterval = 15

                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    if !silent { self.state = .failed("Invalid server response.") }
                    return
                }
                guard http.statusCode == 200 else {
                    if !silent { self.state = .failed("GitHub returned status \(http.statusCode).") }
                    return
                }

                let decoded = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
                let remoteVersion = Self.normalizedVersion(decoded.tagName)
                guard Self.isVersion(remoteVersion, newerThan: currentVersion) else {
                    if !silent {
                        self.state = .upToDate(currentVersion: currentVersion)
                    }
                    return
                }

                guard let asset = Self.pickAsset(from: decoded.assets),
                      let downloadURL = URL(string: asset.browserDownloadURL) else {
                    if !silent {
                        self.state = .failed("Release \(decoded.tagName) has no downloadable .dmg or .zip asset.")
                    }
                    return
                }

                let info = AppReleaseInfo(
                    version: remoteVersion,
                    tagName: decoded.tagName,
                    releaseNotes: decoded.body ?? "",
                    downloadURL: downloadURL,
                    assetName: asset.name
                )
                self.state = .available(info)
            } catch {
                if !silent {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    func installUpdate(_ release: AppReleaseInfo) {
        state = .downloading(progress: 0.05)

        Task {
            do {
                let workDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("PeekableUpdate-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

                let archiveDest = workDir.appendingPathComponent(release.assetName)
                let downloadedURL = try await downloadFile(from: release.downloadURL, to: archiveDest)
                self.state = .installing

                let stagedApp = try await Task.detached(priority: .userInitiated) {
                    try Self.extractApp(from: downloadedURL, in: workDir)
                }.value

                try Self.validateExtractedApp(at: stagedApp)
                try Self.launchReplaceAndRelaunchScript(newAppURL: stagedApp, workDir: workDir)
                NSApp.terminate(nil)
            } catch {
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Version Comparison

    static func normalizedVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("v") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = normalizedVersion(candidate).split(separator: ".").map { Int($0) ?? 0 }
        let b = normalizedVersion(current).split(separator: ".").map { Int($0) ?? 0 }
        let maxLen = max(a.count, b.count)
        for i in 0..<maxLen {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }

    // MARK: - Download & Extraction Helpers

    private func downloadFile(from remoteURL: URL, to destination: URL) async throws -> URL {
        let delegate = DownloadProgressDelegate { [weak self] fraction in
            Task { @MainActor in
                self?.state = .downloading(progress: fraction)
            }
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (tempFileURL, response) = try await session.download(from: remoteURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdaterError.downloadFailed("HTTP \(http.statusCode)")
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempFileURL, to: destination)
        return destination
    }

    nonisolated private static func pickAsset(from assets: [GitHubAssetDTO]) -> GitHubAssetDTO? {
        if let dmg = assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }) {
            return dmg
        }
        return assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
    }

    nonisolated private static func extractApp(from archiveURL: URL, in workDir: URL) throws -> URL {
        let lower = archiveURL.lastPathComponent.lowercased()
        let stagedApp = workDir.appendingPathComponent("Peekable.app", isDirectory: true)

        if lower.hasSuffix(".dmg") {
            let mountDir = workDir.appendingPathComponent("Mount", isDirectory: true)
            try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
            try runCommand("/usr/bin/hdiutil", arguments: [
                "attach", archiveURL.path,
                "-nobrowse", "-readonly",
                "-mountpoint", mountDir.path
            ])
            defer {
                _ = try? runCommand("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force"])
            }

            let sourceApp = mountDir.appendingPathComponent("Peekable.app", isDirectory: true)
            guard FileManager.default.fileExists(atPath: sourceApp.path) else {
                throw UpdaterError.invalidPackage("Peekable.app not found inside disk image.")
            }
            try runCommand("/usr/bin/ditto", arguments: [sourceApp.path, stagedApp.path])
            return stagedApp
        } else if lower.hasSuffix(".zip") {
            let unzipDir = workDir.appendingPathComponent("Unzipped", isDirectory: true)
            try FileManager.default.createDirectory(at: unzipDir, withIntermediateDirectories: true)
            try runCommand("/usr/bin/ditto", arguments: ["-x", "-k", archiveURL.path, unzipDir.path])

            let directApp = unzipDir.appendingPathComponent("Peekable.app", isDirectory: true)
            if FileManager.default.fileExists(atPath: directApp.path) {
                try FileManager.default.moveItem(at: directApp, to: stagedApp)
                return stagedApp
            }
            throw UpdaterError.invalidPackage("Peekable.app not found inside archive.")
        }

        throw UpdaterError.invalidPackage("Unsupported update format: \(archiveURL.lastPathComponent)")
    }

    nonisolated private static func validateExtractedApp(at appURL: URL) throws {
        guard let bundle = Bundle(url: appURL),
              bundle.bundleIdentifier == Bundle.main.bundleIdentifier else {
            throw UpdaterError.invalidPackage("Downloaded app bundle identifier does not match Peekable.")
        }
    }

    nonisolated private static func launchReplaceAndRelaunchScript(newAppURL: URL, workDir: URL) throws {
        let targetAppURL = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptURL = workDir.appendingPathComponent("apply_update.sh")

        let script = """
        #!/bin/sh
        OLD_PID=\(pid)
        TARGET_APP="\(shellEscaped(targetAppURL.path))"
        NEW_APP="\(shellEscaped(newAppURL.path))"
        WORK_DIR="\(shellEscaped(workDir.path))"

        while kill -0 "$OLD_PID" 2>/dev/null; do
            sleep 0.1
        done

        rm -rf "$TARGET_APP"
        mv "$NEW_APP" "$TARGET_APP"
        xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
        open "$TARGET_APP"
        rm -rf "$WORK_DIR"
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [scriptURL.path]
        try process.run()
    }

    nonisolated private static func shellEscaped(_ path: String) -> String {
        path.replacingOccurrences(of: "\"", with: "\\\"")
    }

    @discardableResult
    nonisolated private static func runCommand(_ path: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8) ?? "Command failed"
            throw UpdaterError.installFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
}

private enum UpdaterError: LocalizedError {
    case downloadFailed(String)
    case invalidPackage(String)
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let msg): return "Download failed: \(msg)"
        case .invalidPackage(let msg): return msg
        case .installFailed(let msg): return "Install failed: \(msg)"
        }
    }
}

private struct GitHubReleaseDTO: Decodable {
    let tagName: String
    let body: String?
    let assets: [GitHubAssetDTO]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case body
        case assets
    }
}

private struct GitHubAssetDTO: Decodable {
    let name: String
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
