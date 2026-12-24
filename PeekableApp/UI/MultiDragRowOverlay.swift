import AppKit
import PeekCore
import SwiftUI
import UniformTypeIdentifiers

/// Transparent NSView overlay that handles single/multi-click and initiates a native
/// multi-item `NSDraggingSession` when the user drags a row (> 4pt movement).
struct MultiDragRowOverlay: NSViewRepresentable {
    let node: TreeNode
    let chevronHitMaxX: CGFloat
    let viewModel: PeekViewModel
    let onSingleOrDoubleClick: (NSEvent.ModifierFlags, Int) -> Void

    func makeNSView(context: Context) -> MultiDragOverlayNSView {
        let view = MultiDragOverlayNSView()
        view.coordinator = context.coordinator
        view.chevronHitMaxX = chevronHitMaxX
        return view
    }

    func updateNSView(_ nsView: MultiDragOverlayNSView, context: Context) {
        nsView.chevronHitMaxX = chevronHitMaxX
        context.coordinator.node = node
        context.coordinator.viewModel = viewModel
        context.coordinator.onSingleOrDoubleClick = onSingleOrDoubleClick
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(node: node, viewModel: viewModel, onSingleOrDoubleClick: onSingleOrDoubleClick)
    }

    @MainActor
    final class Coordinator: NSObject, NSDraggingSource, NSFilePromiseProviderDelegate {
        var node: TreeNode
        var viewModel: PeekViewModel
        var onSingleOrDoubleClick: (NSEvent.ModifierFlags, Int) -> Void
        private let promiseQueue = OperationQueue()

        init(
            node: TreeNode,
            viewModel: PeekViewModel,
            onSingleOrDoubleClick: @escaping (NSEvent.ModifierFlags, Int) -> Void
        ) {
            self.node = node
            self.viewModel = viewModel
            self.onSingleOrDoubleClick = onSingleOrDoubleClick
            super.init()
            promiseQueue.maxConcurrentOperationCount = 4
        }

        func startDrag(from view: NSView, with event: NSEvent) {
            if !viewModel.selectedNodeIDs.contains(node.id) {
                viewModel.handleRowClick(node, modifiers: [])
            }

            let targets = viewModel.selectedNodes
            guard !targets.isEmpty else { return }

            let dragItems: [NSDraggingItem] = targets.enumerated().compactMap { index, item in
                let writer: any NSPasteboardWriting
                if let diskURL = item.url {
                    writer = diskURL as NSURL
                } else if !item.isDirectory, let sourceURL = viewModel.sourceURL {
                    let uti = item.contentType?.identifier ?? UTType.data.identifier
                    let promise = NSFilePromiseProvider(fileType: uti, delegate: self)
                    promise.userInfo = ArchivePromiseInfo(node: item, sourceURL: sourceURL)
                    writer = promise
                } else {
                    return nil
                }

                let draggingItem = NSDraggingItem(pasteboardWriter: writer)
                let icon = item.isDirectory
                    ? NSWorkspace.shared.icon(for: .folder)
                    : NSWorkspace.shared.icon(for: item.contentType ?? .data)
                icon.size = NSSize(width: 24, height: 24)

                let localPoint = view.convert(event.locationInWindow, from: nil)
                let offset = CGFloat(min(index, 4)) * 4.0
                let frame = NSRect(
                    x: localPoint.x - 12 + offset,
                    y: localPoint.y - 12 - offset,
                    width: 24,
                    height: 24
                )
                draggingItem.setDraggingFrame(frame, contents: icon)
                return draggingItem
            }

            guard !dragItems.isEmpty else { return }
            view.beginDraggingSession(with: dragItems, event: event, source: self)
        }

        // MARK: - NSDraggingSource

        nonisolated func draggingSession(
            _ session: NSDraggingSession,
            sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            context == .outsideApplication ? .copy : [.copy, .generic]
        }

        // MARK: - NSFilePromiseProviderDelegate

        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            fileNameForType fileType: String
        ) -> String {
            (filePromiseProvider.userInfo as? ArchivePromiseInfo)?.node.name ?? "file"
        }

        nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            promiseQueue
        }

        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            writePromiseTo url: URL,
            completionHandler: @escaping ((any Error)?) -> Void
        ) {
            guard let info = filePromiseProvider.userInfo as? ArchivePromiseInfo else {
                completionHandler(nil)
                return
            }
            nonisolated(unsafe) let finish = completionHandler
            Task.detached(priority: .userInitiated) {
                do {
                    let data = try await PeekEngine.extractData(for: info.node, from: info.sourceURL)
                    try data.write(to: url, options: .atomic)
                    finish(nil)
                } catch {
                    finish(error)
                }
            }
        }
    }
}

private final class ArchivePromiseInfo: @unchecked Sendable {
    let node: TreeNode
    let sourceURL: URL

    init(node: TreeNode, sourceURL: URL) {
        self.node = node
        self.sourceURL = sourceURL
    }
}

final class MultiDragOverlayNSView: NSView {
    weak var coordinator: MultiDragRowOverlay.Coordinator?
    var chevronHitMaxX: CGFloat = 0
    private var mouseDownEvent: NSEvent?
    private var didStartDrag = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if chevronHitMaxX > 0 && local.x < chevronHitMaxX {
            return nil
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        didStartDrag = false

        let mods = event.modifierFlags.intersection([.command, .shift])
        if mods.isEmpty,
           let coordinator,
           !coordinator.viewModel.selectedNodeIDs.contains(coordinator.node.id) {
            coordinator.viewModel.handleRowClick(coordinator.node, modifiers: [])
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let startEvent = mouseDownEvent else { return }
        let dx = event.locationInWindow.x - startEvent.locationInWindow.x
        let dy = event.locationInWindow.y - startEvent.locationInWindow.y
        if hypot(dx, dy) > 4.0 {
            didStartDrag = true
            coordinator?.startDrag(from: self, with: startEvent)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if !didStartDrag {
            coordinator?.onSingleOrDoubleClick(event.modifierFlags, event.clickCount)
        }
        mouseDownEvent = nil
        didStartDrag = false
    }

    override func rightMouseDown(with event: NSEvent) {
        super.rightMouseDown(with: event)
    }
}
