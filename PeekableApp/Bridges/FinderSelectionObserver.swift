import AppKit
import ApplicationServices
import PeekCore

/// Lightweight AXObserver that syncs Finder selection changes to the HUD while it is open.
@MainActor
final class FinderSelectionObserver {
    nonisolated(unsafe) private var observer: AXObserver?
    nonisolated(unsafe) private var finderAppElement: AXUIElement?
    private var debounceTask: Task<Void, Never>?
    private let onSelectionChanged: @MainActor (URL?) -> Void

    init(onSelectionChanged: @escaping @MainActor (URL?) -> Void) {
        self.onSelectionChanged = onSelectionChanged
    }

    deinit {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    func start() {
        stop()
        guard AXIsProcessTrusted(),
              let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) else {
            return
        }

        var obs: AXObserver?
        let status = AXObserverCreate(finder.processIdentifier, { _, _, _, userData in
            guard let userData else { return }
            let watcher = Unmanaged<FinderSelectionObserver>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                watcher.scheduleSync()
            }
        }, &obs)

        guard status == .success, let obs else { return }

        let appElement = AXUIElementCreateApplication(finder.processIdentifier)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(obs, appElement, kAXSelectedChildrenChangedNotification as CFString, selfPtr)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)

        self.observer = obs
        self.finderAppElement = appElement
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.observer = nil
        }
        finderAppElement = nil
    }

    private func scheduleSync() {
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled else { return }
            switch FinderBridge.currentSelection(allowQuickLookHost: true) {
            case .selected(let url):
                onSelectionChanged(url)
            case .empty, .permissionDenied:
                onSelectionChanged(nil)
            }
        }
    }
}
