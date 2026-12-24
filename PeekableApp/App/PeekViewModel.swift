import AppKit
import Combine
import PeekCore
import SwiftUI

@MainActor
final class PeekViewModel: ObservableObject {
    @Published var sourceURL: URL?
    @Published var rootNode: TreeNode?
    @Published var summary: PeekSummary?
    @Published var filteredNodes: [TreeNode] = []
    @Published var selectedNodeID: String?
    @Published var selectedNodeIDs: Set<String> = []
    @Published var keyboardScrollTrigger: Int = 0
    @Published var expandedIDs: Set<String> = []
    @Published var searchQuery: String = "" {
        didSet { handleSearchQueryChanged() }
    }
    @Published var showHidden: Bool = false {
        didSet { recomputeFiltered() }
    }
    @Published var sortOrder: PeekSortOrder = .name {
        didSet { applySortAndFilter() }
    }
    @Published var showSizeBars: Bool = true
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    @Published var isPinned: Bool = false
    @Published var isExtractingAll: Bool = false
    @Published var statusToast: String?
    @Published var finderPermissionDenied: Bool = false
    @Published var navigationStack: [URL] = []

    private var loadTask: Task<Void, Never>?
    private var sizeTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var nodeLookup: [String: TreeNode] = [:]
    private var selectionAnchorID: String?

    var canGoBack: Bool {
        !navigationStack.isEmpty
    }

    var maxTopLevelSize: Int64 {
        filteredNodes.map(\.displaySize).max() ?? 0
    }

    func syncDefaults(from settings: AppSettings) {
        showHidden = settings.showHiddenByDefault
        showSizeBars = settings.showSizeBars
    }

    func cancelBackgroundWork() {
        loadTask?.cancel()
        sizeTask?.cancel()
        searchTask?.cancel()
    }

    func load(url: URL, clearHistory: Bool = true) {
        cancelBackgroundWork()
        if clearHistory {
            navigationStack.removeAll()
        }

        finderPermissionDenied = false
        sourceURL = url
        isLoading = true
        errorMessage = nil
        statusToast = nil
        searchQuery = ""
        expandedIDs = []
        selectedNodeID = nil
        selectedNodeIDs = []
        selectionAnchorID = nil

        loadTask = Task {
            do {
                let result = try await PeekEngine.load(url: url)
                guard !Task.isCancelled else { return }

                var loadedRoot = result.root
                loadedRoot.sortRecursively(by: self.sortOrder)
                self.rootNode = loadedRoot
                self.summary = result.summary
                self.nodeLookup = Self.buildLookup(from: loadedRoot)
                self.recomputeFiltered()
                self.isLoading = false

                if let first = self.filteredNodes.first {
                    self.selectNode(first)
                }

                if case .folder = result.summary.kind {
                    self.startBackgroundSizeCalculation(for: loadedRoot)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.rootNode = nil
                self.summary = nil
                self.filteredNodes = []
                self.isLoading = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func goBack() {
        guard let previous = navigationStack.popLast() else { return }
        load(url: previous, clearHistory: false)
    }

    func showDropzone(permissionDenied: Bool = false) {
        cancelBackgroundWork()
        navigationStack.removeAll()
        sourceURL = nil
        rootNode = nil
        summary = nil
        filteredNodes = []
        selectedNodeID = nil
        selectedNodeIDs = []
        selectionAnchorID = nil
        errorMessage = nil
        isLoading = false
        finderPermissionDenied = permissionDenied
    }

    func selectNode(_ node: TreeNode?) {
        selectedNodeID = node?.id
        if let id = node?.id {
            selectedNodeIDs = [id]
            selectionAnchorID = id
        } else {
            selectedNodeIDs = []
            selectionAnchorID = nil
        }
    }

    func handleRowClick(_ node: TreeNode, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            if selectedNodeIDs.contains(node.id) {
                selectedNodeIDs.remove(node.id)
                if selectedNodeID == node.id {
                    selectedNodeID = selectedNodeIDs.first
                }
            } else {
                selectedNodeIDs.insert(node.id)
                selectedNodeID = node.id
            }
            selectionAnchorID = node.id
        } else if modifiers.contains(.shift) {
            let visible = visibleFlattenedNodes()
            let anchorID = selectionAnchorID ?? selectedNodeID ?? node.id
            if let startIdx = visible.firstIndex(where: { $0.id == anchorID }),
               let endIdx = visible.firstIndex(where: { $0.id == node.id }) {
                let range = min(startIdx, endIdx)...max(startIdx, endIdx)
                selectedNodeIDs = Set(visible[range].map(\.id))
                selectedNodeID = node.id
            } else {
                selectNode(node)
            }
        } else {
            selectNode(node)
        }
    }

    func selectAll() {
        let visible = visibleFlattenedNodes()
        guard !visible.isEmpty else { return }
        selectedNodeIDs = Set(visible.map(\.id))
        if selectedNodeID == nil {
            selectedNodeID = visible.first?.id
        }
        selectionAnchorID = visible.first?.id
    }

    var selectedNode: TreeNode? {
        guard let id = selectedNodeID else { return nil }
        return nodeLookup[id]
    }

    var selectedNodes: [TreeNode] {
        let visible = visibleFlattenedNodes()
        let ordered = visible.filter { selectedNodeIDs.contains($0.id) }
        if !ordered.isEmpty { return ordered }
        if let single = selectedNode { return [single] }
        return []
    }

    /// Flattened list of currently visible nodes in tree order for keyboard navigation.
    func visibleFlattenedNodes() -> [TreeNode] {
        var result: [TreeNode] = []
        func walk(_ nodes: [TreeNode]) {
            for node in nodes {
                result.append(node)
                if node.isDirectory && (expandedIDs.contains(node.id) || !searchQuery.isEmpty) {
                    walk(node.children)
                }
            }
        }
        walk(filteredNodes)
        return result
    }

    func moveSelection(delta: Int, extendSelection: Bool = false) {
        let visible = visibleFlattenedNodes()
        guard !visible.isEmpty else { return }
        guard let currentID = selectedNodeID,
              let idx = visible.firstIndex(where: { $0.id == currentID }) else {
            selectNode(visible.first)
            return
        }
        let nextIdx = max(0, min(visible.count - 1, idx + delta))
        let nextNode = visible[nextIdx]

        if extendSelection {
            let anchorID = selectionAnchorID ?? currentID
            selectionAnchorID = anchorID
            if let anchorIdx = visible.firstIndex(where: { $0.id == anchorID }) {
                let range = min(anchorIdx, nextIdx)...max(anchorIdx, nextIdx)
                selectedNodeIDs = Set(visible[range].map(\.id))
                selectedNodeID = nextNode.id
            } else {
                selectNode(nextNode)
            }
        } else {
            selectNode(nextNode)
        }
        keyboardScrollTrigger &+= 1
    }

    func expandOrCollapseSelected(expand: Bool) {
        guard let node = selectedNode else { return }
        if node.isDirectory {
            if expand {
                expandNode(node)
            } else {
                expandedIDs.remove(node.id)
            }
        } else if expand && ArchiveFormat.detect(filename: node.name) != nil {
            openNestedArchive(node)
        }
    }

    func toggleExpanded(_ node: TreeNode) {
        guard node.isDirectory else { return }
        if expandedIDs.contains(node.id) {
            expandedIDs.remove(node.id)
        } else {
            expandNode(node)
        }
    }

    private func expandNode(_ node: TreeNode) {
        expandedIDs.insert(node.id)
        guard !node.hasLoadedChildren, let dirURL = node.url else { return }

        let targetID = node.id
        let relPath = node.relativePath
        let order = sortOrder
        Task {
            guard let rawChildren = try? await FolderReader.loadDirectChildren(of: dirURL, basePath: relPath) else {
                return
            }
            var dummy = TreeNode(id: targetID, name: "", relativePath: relPath, isDirectory: true, isHidden: false, size: 0, children: rawChildren)
            dummy.sortRecursively(by: order)
            let sortedChildren = dummy.children

            guard var root = self.rootNode else { return }
            if Self.setChildren(sortedChildren, forNodeID: targetID, in: &root) {
                self.rootNode = root
                for child in sortedChildren {
                    self.nodeLookup[child.id] = child
                }
                self.recomputeFiltered()
            }
        }
    }

    func openRootSource() {
        guard let sourceURL else { return }
        if case .folder = summary?.kind {
            NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
        } else {
            NSWorkspace.shared.open(sourceURL)
        }
    }

    func openSelected() {
        let targets = selectedNodes
        guard !targets.isEmpty, let sourceURL else {
            openRootSource()
            return
        }

        // Single nested archive: peek into it inline
        if targets.count == 1, let only = targets.first,
           !only.isDirectory && ArchiveFormat.detect(filename: only.name) != nil {
            openNestedArchive(only)
            return
        }

        let diskDirs = targets.compactMap { $0.isDirectory ? $0.url : nil }
        if !diskDirs.isEmpty && diskDirs.count == targets.count {
            NSWorkspace.shared.activateFileViewerSelecting(diskDirs)
            return
        }

        for node in targets where !node.isDirectory {
            if let diskURL = node.url {
                NSWorkspace.shared.open(diskURL)
            } else {
                Task {
                    do {
                        let tempURL = try await PeekEngine.materializeFileURL(for: node, from: sourceURL)
                        NSWorkspace.shared.open(tempURL)
                    } catch {
                        showToast("Could not open \(node.name): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func openNestedArchive(_ node: TreeNode) {
        guard let currentSource = sourceURL else { return }
        if let diskURL = node.url {
            navigationStack.append(currentSource)
            load(url: diskURL, clearHistory: false)
            return
        }

        isLoading = true
        Task {
            do {
                let tempURL = try await PeekEngine.materializeFileURL(for: node, from: currentSource)
                self.navigationStack.append(currentSource)
                self.load(url: tempURL, clearHistory: false)
            } catch {
                self.isLoading = false
                self.showToast("Could not peek \(node.name): \(error.localizedDescription)")
            }
        }
    }

    func revealInFinder(_ node: TreeNode? = nil) {
        let targets = selectedNodes
        let diskURLs = targets.compactMap(\.url)
        if !diskURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(diskURLs)
        } else if let diskURL = node?.url {
            NSWorkspace.shared.activateFileViewerSelecting([diskURL])
        } else if let sourceURL {
            NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
        }
    }

    func openInTerminal(_ node: TreeNode? = nil) {
        let targetDir: URL?
        if let node, node.isDirectory, let url = node.url {
            targetDir = url
        } else if let node, let url = node.url {
            targetDir = url.deletingLastPathComponent()
        } else if let sourceURL {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir), isDir.boolValue {
                targetDir = sourceURL
            } else {
                targetDir = sourceURL.deletingLastPathComponent()
            }
        } else {
            targetDir = nil
        }

        guard let targetDir,
              let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([targetDir], withApplicationAt: terminalURL, configuration: config)
    }

    func extractSelectedFiles(_ fallbackNode: TreeNode) {
        let files = selectedNodes.filter { !$0.isDirectory }
        let targets = files.isEmpty ? (fallbackNode.isDirectory ? [] : [fallbackNode]) : files
        guard let sourceURL, !targets.isEmpty else { return }

        if targets.count == 1, let single = targets.first {
            let savePanel = NSSavePanel()
            savePanel.nameFieldStringValue = single.name
            if savePanel.runModal() == .OK, let destURL = savePanel.url {
                Task {
                    do {
                        let data = try await PeekEngine.extractData(for: single, from: sourceURL)
                        try data.write(to: destURL, options: .atomic)
                        self.showToast("Saved \(destURL.lastPathComponent)")
                    } catch {
                        self.showToast("Save failed: \(error.localizedDescription)")
                    }
                }
            }
            return
        }

        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.canCreateDirectories = true
        openPanel.prompt = "Extract Here"
        if openPanel.runModal() == .OK, let folderURL = openPanel.url {
            Task {
                var savedCount = 0
                for item in targets {
                    if let data = try? await PeekEngine.extractData(for: item, from: sourceURL) {
                        let dest = folderURL.appendingPathComponent(item.name)
                        if (try? data.write(to: dest, options: .atomic)) != nil {
                            savedCount += 1
                        }
                    }
                }
                self.showToast("Extracted \(savedCount) files to \(folderURL.lastPathComponent)")
            }
        }
    }

    func copySelectedToClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let targets = selectedNodes
        if !targets.isEmpty {
            let diskURLs = targets.compactMap(\.url)
            if !diskURLs.isEmpty {
                pasteboard.writeObjects(diskURLs.map { $0 as NSURL })
                pasteboard.setString(diskURLs.map(\.path).joined(separator: "\n"), forType: .string)
                showToast(diskURLs.count == 1 ? "Copied path: \(targets[0].name)" : "Copied \(diskURLs.count) paths")
            } else {
                let relPaths = targets.map(\.relativePath).joined(separator: "\n")
                pasteboard.setString(relPaths, forType: .string)
                showToast(targets.count == 1 ? "Copied archive path: \(targets[0].relativePath)" : "Copied \(targets.count) archive paths")
            }
        } else if let sourceURL {
            pasteboard.writeObjects([sourceURL as NSURL])
            pasteboard.setString(sourceURL.path, forType: .string)
            showToast("Copied path")
        }
    }

    func extractAllArchive() {
        guard let sourceURL, case .archive = summary?.kind, !isExtractingAll else { return }
        isExtractingAll = true
        Task {
            do {
                let destFolder = try await PeekEngine.extractAll(archiveURL: sourceURL)
                self.isExtractingAll = false
                self.showToast("Extracted to \(destFolder.lastPathComponent)")
                NSWorkspace.shared.activateFileViewerSelecting([destFolder])
            } catch {
                self.isExtractingAll = false
                self.showToast("Extract failed: \(error.localizedDescription)")
            }
        }
    }

    func showToast(_ message: String) {
        statusToast = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if self.statusToast == message {
                self.statusToast = nil
            }
        }
    }

    // MARK: - Filtering, Sorting & Background Tasks

    private func applySortAndFilter() {
        guard var root = rootNode else { return }
        root.sortRecursively(by: sortOrder)
        rootNode = root
        recomputeFiltered()
    }

    private func handleSearchQueryChanged() {
        searchTask?.cancel()
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        // If searching inside a lazy folder, merge deep search results asynchronously
        if !trimmed.isEmpty, case .folder = summary?.kind, let folderURL = sourceURL {
            recomputeFiltered()
            let includeHidden = showHidden
            searchTask = Task {
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled else { return }
                let deepMatches = await FolderReader.searchDeep(
                    in: folderURL,
                    query: trimmed,
                    showHidden: includeHidden
                )
                guard !Task.isCancelled else { return }
                var lookup = self.nodeLookup
                for item in deepMatches {
                    lookup[item.id] = item
                }
                self.nodeLookup = lookup
                self.filteredNodes = deepMatches
            }
        } else {
            recomputeFiltered()
        }
    }

    private func recomputeFiltered() {
        guard let rootNode else {
            filteredNodes = []
            return
        }
        filteredNodes = rootNode.filtered(query: searchQuery, showHidden: showHidden)
    }

    private func startBackgroundSizeCalculation(for root: TreeNode) {
        sizeTask?.cancel()
        let topDirs = root.children.filter { $0.isDirectory && $0.url != nil }
        guard !topDirs.isEmpty else { return }

        sizeTask = Task {
            var runningTotal: Int64 = root.children.filter { !$0.isDirectory }.reduce(0) { $0 + $1.size }
            var pendingUpdates = 0
            for (index, dir) in topDirs.enumerated() {
                if Task.isCancelled { return }
                guard let dirURL = dir.url else { continue }
                let size = await FolderReader.computeDirectorySize(url: dirURL)
                if Task.isCancelled { return }
                runningTotal += size

                if var currentRoot = self.rootNode,
                   Self.setComputedSize(size, forNodeID: dir.id, in: &currentRoot) {
                    self.rootNode = currentRoot
                    self.nodeLookup[dir.id]?.computedSize = size
                    pendingUpdates += 1

                    let isLast = (index == topDirs.count - 1)
                    if pendingUpdates >= 5 || isLast {
                        pendingUpdates = 0
                        if self.sortOrder == .size {
                            currentRoot.sortRecursively(by: .size)
                            self.rootNode = currentRoot
                        }
                        if self.searchQuery.isEmpty {
                            self.recomputeFiltered()
                        }
                        if let s = self.summary {
                            self.summary = PeekSummary(
                                kind: s.kind,
                                title: s.title,
                                sourceURL: s.sourceURL,
                                itemCount: s.itemCount,
                                totalSize: runningTotal,
                                compressedSize: s.compressedSize
                            )
                        }
                    }
                }
            }
        }
    }

    private static func setComputedSize(_ size: Int64, forNodeID id: String, in node: inout TreeNode) -> Bool {
        if node.id == id {
            node.computedSize = size
            return true
        }
        for i in node.children.indices {
            if node.children[i].id == id {
                node.children[i].computedSize = size
                return true
            }
        }
        return false
    }

    private static func setChildren(_ children: [TreeNode], forNodeID id: String, in node: inout TreeNode) -> Bool {
        if node.id == id {
            node.children = children
            node.hasLoadedChildren = true
            return true
        }
        for i in node.children.indices {
            if setChildren(children, forNodeID: id, in: &node.children[i]) {
                return true
            }
        }
        return false
    }

    private static func buildLookup(from root: TreeNode) -> [String: TreeNode] {
        var map: [String: TreeNode] = [:]
        func walk(_ node: TreeNode) {
            map[node.id] = node
            for child in node.children {
                walk(child)
            }
        }
        walk(root)
        return map
    }
}
