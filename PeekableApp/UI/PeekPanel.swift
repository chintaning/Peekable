import AppKit
import SwiftUI

/// Non-activating floating HUD panel styled to match macOS native Quick Look.
final class PeekPanel: NSPanel {
    var onEscapePressed: (() -> Void)?
    var onArrowUp: (() -> Void)?
    var onArrowDown: (() -> Void)?
    var onShiftArrowUp: (() -> Void)?
    var onShiftArrowDown: (() -> Void)?
    var onArrowLeft: (() -> Void)?
    var onArrowRight: (() -> Void)?
    var onReturnPressed: (() -> Void)?
    var onSpacebarPressed: (() -> Void)?
    var onSelectAll: (() -> Void)?

    init<Content: View>(rootView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        appearance = NSAppearance(named: .darkAqua)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        minSize = NSSize(width: 560, height: 320)
        animationBehavior = .utilityWindow

        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        let visualEffect = NSVisualEffectView()
        visualEffect.appearance = NSAppearance(named: .darkAqua)
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 16
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 1
        visualEffect.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hostingView)

        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor)
        ])

        contentView = visualEffect
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.keyCode == 53 { // Esc
                onEscapePressed?()
                return
            }

            // Let the search TextField handle typing and cursor left/right when focused.
            let isEditingText = firstResponder is NSTextView
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            if mods.isEmpty {
                switch event.keyCode {
                case 126: // Up Arrow
                    onArrowUp?()
                    return
                case 125: // Down Arrow
                    onArrowDown?()
                    return
                case 123 where !isEditingText: // Left Arrow
                    onArrowLeft?()
                    return
                case 124 where !isEditingText: // Right Arrow
                    onArrowRight?()
                    return
                case 36: // Return
                    onReturnPressed?()
                    return
                case 49 where !isEditingText: // Spacebar
                    onSpacebarPressed?()
                    return
                default:
                    break
                }
            } else if mods == .shift {
                switch event.keyCode {
                case 126: // Shift + Up Arrow
                    onShiftArrowUp?()
                    return
                case 125: // Shift + Down Arrow
                    onShiftArrowDown?()
                    return
                default:
                    break
                }
            } else if mods == .command && event.keyCode == 0 && !isEditingText { // Cmd + A
                onSelectAll?()
                return
            }
        }

        super.sendEvent(event)
    }
}
