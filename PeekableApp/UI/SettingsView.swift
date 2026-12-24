import AppKit
import Carbon.HIToolbox
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var updater = AppUpdater.shared
    @State private var isRecordingHotkey = false
    @State private var accessibilityGranted = SpacebarOverrideManager.isAccessibilityGranted
    @State private var automationGranted = FinderBridge.checkAutomationPermission()

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at login", isOn: $settings.launchAtLogin)
                if let error = settings.launchAtLoginError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Show hidden dotfiles by default (⌘⇧.)", isOn: $settings.showHiddenByDefault)
                Toggle("Show relative size bars in tree", isOn: $settings.showSizeBars)
            }

            Section("Permissions") {
                HStack {
                    Label("Automation (Finder)", systemImage: "command")
                    Spacer()
                    if automationGranted {
                        Text("Granted")
                            .foregroundStyle(.green)
                    } else {
                        Button("Grant Access…") {
                            _ = FinderBridge.checkAutomationPermission()
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }
                .font(.system(size: 13))

                HStack {
                    Label("Accessibility", systemImage: "accessibility")
                    Spacer()
                    if accessibilityGranted {
                        Text("Granted")
                            .foregroundStyle(.green)
                    } else {
                        Button("Grant Access…") {
                            SpacebarOverrideManager.promptForAccessibility()
                        }
                        .controlSize(.small)
                    }
                }
                .font(.system(size: 13))
                
                Text("Automation is required for peeking Finder selections. Accessibility is required for Spacebar override and live sync.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }

            Section("Finder Integration") {
                Toggle("Override Spacebar in Finder", isOn: $settings.overrideSpacebarInFinder)
                Toggle("Live Finder selection sync", isOn: $settings.liveFinderSync)

                if (settings.overrideSpacebarInFinder || settings.liveFinderSync) && !accessibilityGranted {
                    Text("Accessibility permission required for these features.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("Spacebar opens Peekable for folders & archives while passing regular files through to Quick Look.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Global Hotkey") {
                HStack {
                    Text("Peek Finder Selection")
                    Spacer()

                    HotkeyRecorderButton(
                        displayString: settings.hotkeyDisplayString,
                        isRecording: $isRecordingHotkey,
                        onRecord: { keyCode, modifiers in
                            settings.setHotkey(keyCode: keyCode, modifiers: modifiers)
                        },
                        onRecordingChanged: { recording in
                            settings.onRecordingStateChanged?(recording)
                        }
                    )
                    .frame(width: 140, height: 24)

                    Button("Reset") {
                        isRecordingHotkey = false
                        settings.onRecordingStateChanged?(false)
                        settings.setHotkey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                Text("Click the shortcut field, then press a modifier + key (e.g. ⌥ Space or ⌘⇧P).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $settings.autoCheckUpdates)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Current Version: v\(updater.currentVersion)")
                            .font(.system(size: 12, weight: .medium))
                        updateStatusSubtitle
                    }

                    Spacer()

                    updateActionButton
                }

                if case .downloading(let progress) = updater.state {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                }

                if case .available(let release) = updater.state, !release.releaseNotes.isEmpty {
                    Text(release.releaseNotes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 500)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissionStatus()
        }
        .task {
            while !Task.isCancelled && (!accessibilityGranted || !automationGranted) {
                try? await Task.sleep(for: .seconds(2))
                refreshPermissionStatus()
            }
        }
        .onDisappear {
            if isRecordingHotkey {
                isRecordingHotkey = false
                settings.onRecordingStateChanged?(false)
            }
        }
    }

    private func refreshPermissionStatus() {
        let axGranted = SpacebarOverrideManager.isAccessibilityGranted
        if axGranted != accessibilityGranted {
            accessibilityGranted = axGranted
            if axGranted && settings.overrideSpacebarInFinder {
                settings.onSpacebarOverrideChanged?(true)
            }
        }
        
        if !automationGranted {
            let autoGranted = FinderBridge.checkAutomationPermission()
            if autoGranted != automationGranted {
                automationGranted = autoGranted
            }
        }
    }

    @ViewBuilder
    private var updateStatusSubtitle: some View {
        switch updater.state {
        case .idle:
            Text("Settings and preferences are preserved when updating.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .checking:
            Text("Checking GitHub Releases…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .upToDate(let v):
            Text("Peekable v\(v) is up to date.")
                .font(.caption)
                .foregroundStyle(.green)
        case .available(let release):
            Text("Peekable v\(release.version) is available!")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
        case .downloading(let progress):
            Text("Downloading \(Int(progress * 100))%…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .installing:
            Text("Installing & relaunching…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var updateActionButton: some View {
        switch updater.state {
        case .checking, .downloading, .installing:
            ProgressView()
                .controlSize(.small)
        case .available(let release):
            Button("Install & Relaunch") {
                updater.installUpdate(release)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        default:
            Button("Check for Updates") {
                updater.checkForUpdates(silent: false)
            }
            .controlSize(.small)
        }
    }
}

private struct HotkeyRecorderButton: NSViewRepresentable {
    let displayString: String
    @Binding var isRecording: Bool
    let onRecord: (UInt32, UInt32) -> Void
    let onRecordingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> HotkeyCaptureNSView {
        let view = HotkeyCaptureNSView()
        view.onRecord = { keyCode, modifiers in
            onRecord(keyCode, modifiers)
        }
        view.onRecordingChanged = { recording in
            DispatchQueue.main.async {
                if self.isRecording != recording {
                    self.isRecording = recording
                }
                self.onRecordingChanged(recording)
            }
        }
        view.updateDisplay(displayString, isRecording: isRecording)
        return view
    }

    func updateNSView(_ nsView: HotkeyCaptureNSView, context: Context) {
        nsView.updateDisplay(displayString, isRecording: isRecording)
        if !isRecording && nsView.isRecording {
            nsView.stopRecording()
        }
    }
}

private final class HotkeyCaptureNSView: NSView {
    private let label = NSTextField(labelWithString: "")
    private(set) var isRecording = false

    var onRecord: ((UInt32, UInt32) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1

        label.alignment = .center
        label.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    func updateDisplay(_ text: String, isRecording: Bool) {
        if self.isRecording {
            label.stringValue = "Type shortcut…"
            label.textColor = .controlAccentColor
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        } else {
            label.stringValue = text
            label.textColor = .labelColor
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    override func mouseDown(with event: NSEvent) {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    override func resignFirstResponder() -> Bool {
        if isRecording {
            stopRecording()
        }
        return super.resignFirstResponder()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else { return super.performKeyEquivalent(with: event) }
        return handleCapturedKeyEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        _ = handleCapturedKeyEvent(event)
    }

    private func startRecording() {
        isRecording = true
        window?.makeFirstResponder(self)
        updateDisplay(label.stringValue, isRecording: true)
        onRecordingChanged?(true)
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        updateDisplay(label.stringValue, isRecording: false)
        onRecordingChanged?(false)
    }

    private func handleCapturedKeyEvent(_ event: NSEvent) -> Bool {
        let mods = HotkeyManager.carbonModifiers(from: event.modifierFlags)
        if event.keyCode == UInt16(kVK_Escape) && mods == 0 {
            stopRecording()
            return true
        }
        // Require at least one modifier key (⌘, ⌥, ⌃, or ⇧)
        guard mods != 0 else {
            NSSound.beep()
            return true
        }
        isRecording = false
        onRecord?(UInt32(event.keyCode), mods)
        onRecordingChanged?(false)
        return true
    }
}
