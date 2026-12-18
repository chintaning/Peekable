import AppKit
import Carbon.HIToolbox
import Combine
import PeekCore
import Quartz
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var statusItem: NSStatusItem?
    private var peekPanel: PeekPanel?
    private var settingsWindow: NSWindow?
    private var hotkeyManager: HotkeyManager?
    private var spacebarManager: SpacebarOverrideManager?
    private var finderObserver: FinderSelectionObserver?
    private var previousApplication: NSRunningApplication?
    private var quickLookPreviewURLs: [URL] = []

    private let viewModel = PeekViewModel()
    private let settings = AppSettings.shared
    private var updateCancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        prewarmPanel()
        setupHotkey()

        updateCancellable = AppUpdater.shared.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.statusItem?.menu = self.buildStatusMenu()
            }

        if settings.autoCheckUpdates {
            AppUpdater.shared.checkForUpdates(silent: true)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowResignKey(_:)),
            name: NSWindow.didResignKeyNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        Task {
            await TempCache.shared.clearAll()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, PeekEngine.isSupported(url: url) else { return }
        showPanel(with: url)
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = Self.makeMenuBarIcon()
            button.image?.accessibilityDescription = "Peekable"
        }
        item.menu = buildStatusMenu()
        self.statusItem = item
    }

    private static func makeMenuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()

            let circleCenter = NSPoint(x: 9, y: 7.2)
            let circleRadius: CGFloat = 3.3
            let circleRect = NSRect(
                x: circleCenter.x - circleRadius,
                y: circleCenter.y - circleRadius,
                width: circleRadius * 2,
                height: circleRadius * 2
            )
            let circle = NSBezierPath(ovalIn: circleRect)
            circle.lineWidth = 1.65
            circle.stroke()

            let arc = NSBezierPath()
            arc.lineWidth = 1.75
            arc.lineCapStyle = .round
            arc.appendArc(
                withCenter: NSPoint(x: 9, y: 7.2),
                radius: 6.3,
                startAngle: 15,
                endAngle: 165,
                clockwise: false
            )
            arc.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }

    private func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()

        let peekItem = NSMenuItem(
            title: "Peek Finder Selection (\(settings.hotkeyDisplayString))",
            action: #selector(triggerPeekFromHotkey),
            keyEquivalent: ""
        )
        peekItem.target = self
        menu.addItem(peekItem)

        let openItem = NSMenuItem(
            title: "Open Folder or Archive…",
            action: #selector(openFileDialog),
            keyEquivalent: "o"
        )
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updateTitle: String
        if case .available(let release) = AppUpdater.shared.state {
            updateTitle = "Update Available (v\(release.version))…"
        } else {
            updateTitle = "Check for Updates…"
        }
        let updateItem = NSMenuItem(
            title: updateTitle,
            action: #selector(checkForUpdatesFromMenu),
            keyEquivalent: ""
        )
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Peekable",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        return menu
    }

    // MARK: - Hotkey & Panel Lifecycle

    private func setupHotkey() {
        let manager = HotkeyManager { [weak self] in
            self?.toggleOrTriggerPeek()
        }
        manager.register(keyCode: settings.hotkeyKeyCode, carbonModifiers: settings.hotkeyModifiers)
        self.hotkeyManager = manager

        settings.onHotkeyChanged = { [weak self] in
            guard let self else { return }
            self.hotkeyManager?.register(
                keyCode: self.settings.hotkeyKeyCode,
                carbonModifiers: self.settings.hotkeyModifiers
            )
            self.statusItem?.menu = self.buildStatusMenu()
        }

        settings.onRecordingStateChanged = { [weak self] isRecording in
            guard let self else { return }
            if isRecording {
                self.hotkeyManager?.unregister()
            } else {
                self.hotkeyManager?.register(
                    keyCode: self.settings.hotkeyKeyCode,
                    carbonModifiers: self.settings.hotkeyModifiers
                )
            }
        }

        setupSpacebarAndFinderSync()
    }

    private func setupSpacebarAndFinderSync() {
        let spacebar = SpacebarOverrideManager { [weak self] in
            guard let self else { return false }
            if let panel = self.peekPanel, panel.isVisible {
                self.closePanel()
                return true
            }
            if case .selected(let url) = FinderBridge.currentSelection(),
               PeekEngine.isSupported(url: url) {
                self.showPanel(with: url)
                return true
            }
            return false
        }
        self.spacebarManager = spacebar
        if settings.overrideSpacebarInFinder {
            _ = spacebar.start()
        }

        settings.onSpacebarOverrideChanged = { [weak self] enabled in
            guard let self else { return }
            if enabled {
                if !SpacebarOverrideManager.isAccessibilityGranted {
                    SpacebarOverrideManager.promptForAccessibility()
                }
                _ = self.spacebarManager?.start()
            } else {
                self.spacebarManager?.stop()
            }
        }

        self.finderObserver = FinderSelectionObserver { [weak self] newURL in
            guard let self, self.peekPanel?.isVisible == true else { return }
            if let newURL, PeekEngine.isSupported(url: newURL) {
                if self.viewModel.sourceURL != newURL {
                    self.viewModel.load(url: newURL)
                }
            } else {
                self.closePanel()
            }
        }
    }

    private func prewarmPanel() {
        let rootView = PeekPanelView(viewModel: viewModel) { [weak self] in
            self?.closePanel()
        }
        let panel = PeekPanel(rootView: rootView)
        panel.delegate = self
        panel.onEscapePressed = { [weak self] in
            self?.handleEscapePressed()
        }
        panel.onArrowUp = { [weak self] in
            self?.viewModel.moveSelection(delta: -1, extendSelection: false)
        }
        panel.onArrowDown = { [weak self] in
            self?.viewModel.moveSelection(delta: 1, extendSelection: false)
        }
        panel.onShiftArrowUp = { [weak self] in
            self?.viewModel.moveSelection(delta: -1, extendSelection: true)
        }
        panel.onShiftArrowDown = { [weak self] in
            self?.viewModel.moveSelection(delta: 1, extendSelection: true)
        }
        panel.onSelectAll = { [weak self] in
            self?.viewModel.selectAll()
        }
        panel.onArrowLeft = { [weak self] in
            self?.viewModel.expandOrCollapseSelected(expand: false)
        }
        panel.onArrowRight = { [weak self] in
            self?.viewModel.expandOrCollapseSelected(expand: true)
        }
        panel.onReturnPressed = { [weak self] in
            self?.viewModel.openSelected()
        }
        panel.onSpacebarPressed = { [weak self] in
            self?.toggleInnerQuickLook()
        }
        self.peekPanel = panel
    }

    @objc private func triggerPeekFromHotkey() {
        toggleOrTriggerPeek()
    }

    private func toggleOrTriggerPeek() {
        if let panel = peekPanel, panel.isVisible {
            closePanel()
            return
        }

        viewModel.syncDefaults(from: settings)

        switch FinderBridge.currentSelection() {
        case .selected(let url) where PeekEngine.isSupported(url: url):
            showPanel(with: url)
        case .permissionDenied:
            showFinderPermissionAlert()
        case .selected, .empty:
            // Do not open the panel when no supported folder or archive is selected.
            break
        }
    }

    private func showFinderPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = "Finder Access Needed"
        alert.informativeText = "Allow Peekable to control Finder in System Settings → Privacy & Security → Automation so it can peek your selected folder or archive."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showPanel(with url: URL) {
        viewModel.syncDefaults(from: settings)
        viewModel.load(url: url)
        presentPanelCentered()
    }

    private func presentPanelCentered() {
        guard let panel = peekPanel else { return }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApplication = front
        }
        if !panel.isVisible {
            if let screen = NSScreen.main ?? NSScreen.screens.first {
                let frame = screen.visibleFrame
                let origin = NSPoint(
                    x: frame.midX - panel.frame.width / 2,
                    y: frame.midY - panel.frame.height / 2 + 20
                )
                panel.setFrameOrigin(origin)
            }
        }
        panel.makeKeyAndOrderFront(nil)
        if settings.liveFinderSync {
            finderObserver?.start()
        }
    }

    func handleEscapePressed() {
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let qlPanel = QLPreviewPanel.shared(),
           qlPanel.isVisible {
            qlPanel.orderOut(nil)
            return
        }
        if !viewModel.searchQuery.isEmpty || (peekPanel?.firstResponder is NSTextView) {
            viewModel.searchQuery = ""
            peekPanel?.makeFirstResponder(nil)
            return
        }
        closePanel()
    }

    func toggleInnerQuickLook() {
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let qlPanel = QLPreviewPanel.shared(),
           qlPanel.isVisible {
            qlPanel.orderOut(nil)
            return
        }

        let targets = viewModel.selectedNodes
        guard !targets.isEmpty, let sourceURL = viewModel.sourceURL else { return }

        Task {
            var urls: [URL] = []
            for node in targets {
                if let diskURL = node.url {
                    urls.append(diskURL)
                } else if !node.isDirectory,
                          let tempURL = try? await PeekEngine.materializeFileURL(for: node, from: sourceURL) {
                    urls.append(tempURL)
                }
            }
            guard !urls.isEmpty else { return }
            self.quickLookPreviewURLs = urls
            if let qlPanel = QLPreviewPanel.shared() {
                qlPanel.dataSource = self
                qlPanel.delegate = self
                qlPanel.reloadData()
                qlPanel.makeKeyAndOrderFront(nil)
            }
        }
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { quickLookPreviewURLs.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            quickLookPreviewURLs[index] as NSURL
        }
    }

    func closePanel() {
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let qlPanel = QLPreviewPanel.shared(),
           qlPanel.isVisible {
            qlPanel.orderOut(nil)
        }
        finderObserver?.stop()
        peekPanel?.orderOut(nil)
        viewModel.isPinned = false
        viewModel.cancelBackgroundWork()
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
            previousApplication?.activate()
        }
        previousApplication = nil
        Task {
            await TempCache.shared.clearAll()
        }
    }

    @objc private func handleWindowResignKey(_ notification: Notification) {
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let qlPanel = QLPreviewPanel.shared(),
           qlPanel.isVisible {
            return
        }
        guard let window = notification.object as? NSWindow,
              window === peekPanel,
              !viewModel.isPinned else {
            return
        }
        closePanel()
    }

    @objc private func openFileDialog() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            .folder,
            .zip,
            UTType(filenameExtension: "tar") ?? .archive,
            UTType(filenameExtension: "gz") ?? .archive,
            UTType(filenameExtension: "tgz") ?? .archive
        ]
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            showPanel(with: url)
        }
    }

    @objc private func checkForUpdatesFromMenu() {
        openSettings()
        if case .available = AppUpdater.shared.state {
            return
        }
        AppUpdater.shared.checkForUpdates(silent: false)
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let hosting = NSHostingController(rootView: SettingsView(settings: settings))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Peekable Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
