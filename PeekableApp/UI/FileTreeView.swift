import AppKit
import PeekCore
import SwiftUI
import UniformTypeIdentifiers

struct FileTreeView: View {
    @ObservedObject var viewModel: PeekViewModel
    @FocusState private var isSearchFocused: Bool
    let focusSearchTrigger: Int

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider().opacity(0.25)
            columnHeader
            Divider().opacity(0.25)

            if viewModel.filteredNodes.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(viewModel.filteredNodes.enumerated()), id: \.element.id) { index, node in
                                TreeRowHierarchy(
                                    node: node,
                                    depth: 0,
                                    rowIndex: index,
                                    viewModel: viewModel
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onChange(of: viewModel.selectedNodeID) { _, newID in
                        if let newID {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(newID, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: focusSearchTrigger) { _, _ in
            isSearchFocused = true
        }
    }

    private var columnHeader: some View {
        HStack(spacing: 8) {
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Date Modified")
                .frame(width: 130, alignment: .leading)
            Text("Size")
                .frame(width: 72, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.03))
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Filter files (⌘F)", text: $viewModel.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isSearchFocused)

            if !viewModel.searchQuery.isEmpty {
                Button {
                    viewModel.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.04))
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Spacer()
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text(viewModel.searchQuery.isEmpty ? "Folder is empty" : "No matching files")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TreeRowHierarchy: View {
    let node: TreeNode
    let depth: Int
    let rowIndex: Int
    @ObservedObject var viewModel: PeekViewModel

    private var isExpanded: Bool {
        viewModel.expandedIDs.contains(node.id) || !viewModel.searchQuery.isEmpty
    }

    var body: some View {
        let maxRootSize = viewModel.maxTopLevelSize
        TreeRowView(
            node: node,
            depth: depth,
            isAlternateRow: rowIndex % 2 == 1,
            maxSiblingSize: depth == 0 ? maxRootSize : 0,
            showSizeBar: viewModel.showSizeBars,
            isSelected: viewModel.selectedNodeIDs.contains(node.id),
            isExpanded: isExpanded,
            onSelect: {
                let mods = NSApp.currentEvent?.modifierFlags ?? []
                viewModel.handleRowClick(node, modifiers: mods)
            },
            onToggleExpand: {
                viewModel.toggleExpanded(node)
            },
            onDoubleClick: {
                if node.isDirectory {
                    viewModel.toggleExpanded(node)
                } else {
                    viewModel.openSelected()
                }
            },
            dragProvider: {
                makeDragItemProvider(for: node)
            }
        )
        .contextMenu {
            rowContextMenu(for: node)
        }
        .id(node.id)

        if node.isDirectory && isExpanded {
            ForEach(Array(node.children.enumerated()), id: \.element.id) { idx, child in
                TreeRowHierarchy(
                    node: child,
                    depth: depth + 1,
                    rowIndex: rowIndex + idx + 1,
                    viewModel: viewModel
                )
            }
        }
    }

    private func makeDragItemProvider(for node: TreeNode) -> NSItemProvider {
        if let diskURL = node.url {
            return NSItemProvider(object: diskURL as NSURL)
        }

        let provider = NSItemProvider()
        guard let sourceURL = viewModel.sourceURL, !node.isDirectory else {
            return provider
        }

        let typeID = node.contentType?.identifier ?? UTType.data.identifier
        provider.suggestedName = node.name
        provider.registerFileRepresentation(
            forTypeIdentifier: typeID,
            fileOptions: [],
            visibility: .all
        ) { completion in
            Task {
                do {
                    let extractedURL = try await PeekEngine.materializeFileURL(for: node, from: sourceURL)
                    completion(extractedURL, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }

    @ViewBuilder
    private func rowContextMenu(for node: TreeNode) -> some View {
        let isPartOfMulti = viewModel.selectedNodeIDs.contains(node.id) && viewModel.selectedNodeIDs.count > 1
        let count = isPartOfMulti ? viewModel.selectedNodeIDs.count : 1
        let isNestedArchive = !isPartOfMulti && !node.isDirectory && ArchiveFormat.detect(filename: node.name) != nil

        Button(isPartOfMulti ? "Open (\(count) items)" : (isNestedArchive ? "Peek Inside Archive" : "Open")) {
            if !viewModel.selectedNodeIDs.contains(node.id) {
                viewModel.selectNode(node)
            }
            viewModel.openSelected()
        }

        if node.url != nil {
            Button(isPartOfMulti ? "Reveal \(count) Items in Finder" : "Reveal in Finder") {
                if !viewModel.selectedNodeIDs.contains(node.id) {
                    viewModel.selectNode(node)
                }
                viewModel.revealInFinder(node)
            }
        } else if !node.isDirectory || isPartOfMulti {
            Button(isPartOfMulti ? "Extract \(count) Files…" : "Extract File…") {
                if !viewModel.selectedNodeIDs.contains(node.id) {
                    viewModel.selectNode(node)
                }
                viewModel.extractSelectedFiles(node)
            }
        }

        Divider()

        Button(isPartOfMulti ? "Copy \(count) Paths" : "Copy Path") {
            if !viewModel.selectedNodeIDs.contains(node.id) {
                viewModel.selectNode(node)
            }
            viewModel.copySelectedToClipboard()
        }

        if node.url != nil {
            Button("Open in Terminal") {
                viewModel.openInTerminal(node)
            }
        }
    }
}

private struct TreeRowView: View {
    let node: TreeNode
    let depth: Int
    let isAlternateRow: Bool
    let maxSiblingSize: Int64
    let showSizeBar: Bool
    let isSelected: Bool
    let isExpanded: Bool
    let onSelect: () -> Void
    let onToggleExpand: () -> Void
    let onDoubleClick: () -> Void
    let dragProvider: () -> NSItemProvider

    private var sizeFraction: CGFloat {
        guard showSizeBar, maxSiblingSize > 0 else { return 0 }
        let s = node.displaySize
        guard s > 0 else { return 0 }
        return min(1.0, max(0.02, CGFloat(s) / CGFloat(maxSiblingSize)))
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                if node.isDirectory {
                    Button(action: onToggleExpand) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary))
                            .frame(width: 12, height: 12)
                    }
                    .buttonStyle(.plain)
                } else {
                    Spacer().frame(width: 12)
                }

                Image(nsImage: iconForNode(node))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 16, height: 16)

                Text(node.name)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(
                        isSelected
                        ? AnyShapeStyle(.white)
                        : (node.isHidden ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    )
            }
            .padding(.leading, CGFloat(depth) * 16)
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(formattedDate(node.modifiedDate))
                .font(.system(size: 11))
                .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .frame(width: 130, alignment: .leading)

            Group {
                if !node.isDirectory {
                    Text(ByteCountFormatter.string(fromByteCount: node.size, countStyle: .file))
                } else if let computed = node.computedSize {
                    Text(ByteCountFormatter.string(fromByteCount: computed, countStyle: .file))
                } else if node.hasLoadedChildren {
                    Text("\(node.children.count) items")
                } else {
                    Text("--")
                }
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary))
            .frame(width: 72, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(
            ZStack(alignment: .leading) {
                if isAlternateRow && !isSelected {
                    Color.white.opacity(0.025)
                }
                if sizeFraction > 0 && !isSelected {
                    GeometryReader { geo in
                        Color.white.opacity(0.045)
                            .frame(width: geo.size.width * sizeFraction)
                    }
                }
                if isSelected {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: .selectedContentBackgroundColor))
                        .padding(.horizontal, 4)
                }
            }
        )
        .contentShape(Rectangle())
        .onTapGesture {
            let isDoubleClick = (NSApp.currentEvent?.clickCount ?? 1) >= 2
            onSelect()
            if isDoubleClick {
                onDoubleClick()
            }
        }
        .onDrag {
            dragProvider()
        }
    }

    private func iconForNode(_ node: TreeNode) -> NSImage {
        IconCache.shared.icon(for: node)
    }

    private func formattedDate(_ date: Date?) -> String {
        guard let date else { return "--" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

@MainActor
private final class IconCache {
    static let shared = IconCache()
    private var cache: [String: NSImage] = [:]

    func icon(for node: TreeNode) -> NSImage {
        let key = node.isDirectory ? "__folder__" : (node.fileExtension.isEmpty ? "__data__" : node.fileExtension)
        if let cached = cache[key] {
            return cached
        }
        let image: NSImage
        if node.isDirectory {
            image = NSWorkspace.shared.icon(for: .folder)
        } else if let utType = node.contentType {
            image = NSWorkspace.shared.icon(for: utType)
        } else {
            image = NSWorkspace.shared.icon(for: .data)
        }
        cache[key] = image
        return image
    }
}
