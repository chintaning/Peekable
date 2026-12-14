import AppKit
import ApplicationServices
import Carbon.HIToolbox
import PeekCore

/// Opt-in CGEventTap that intercepts Spacebar in Finder when a folder or supported archive is selected,
/// passing regular files (and active native Quick Look dismissal) through to Finder.
@MainActor
final class SpacebarOverrideManager {
    nonisolated(unsafe) private var eventTap: CFMachPort?
    nonisolated(unsafe) private var runLoopSource: CFRunLoopSource?
    private let onSpacebarTriggered: @MainActor () -> Bool

    init(onSpacebarTriggered: @escaping @MainActor () -> Bool) {
        self.onSpacebarTriggered = onSpacebarTriggered
    }

    deinit {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
    }

    static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    static func promptForAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @discardableResult
    func start() -> Bool {
        stop()
        guard AXIsProcessTrusted() else { return false }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let manager = Unmanaged<SpacebarOverrideManager>.fromOpaque(userInfo).takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = manager.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                guard type == .keyDown else {
                    return Unmanaged.passUnretained(event)
                }

                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let flags = event.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
                guard keyCode == Int64(kVK_Space), flags.isEmpty else {
                    return Unmanaged.passUnretained(event)
                }

                let handled = MainActor.assumeIsolated {
                    manager.handleSpacebarIfEligible()
                }
                return handled ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    func stop() {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            self.eventTap = nil
        }
    }

    private func handleSpacebarIfEligible() -> Bool {
        if isFocusedElementTextInput() {
            return false
        }

        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard frontBundle == "com.apple.finder" || frontBundle == Bundle.main.bundleIdentifier else {
            return false
        }

        // Never stack Peekable on top of an already-open native Quick Look window;
        // let Spacebar close native Quick Look cleanly.
        if Self.isNativeQuickLookOnScreen() {
            return false
        }

        return onSpacebarTriggered()
    }

    static func isNativeQuickLookOnScreen() -> Bool {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in windowList {
            let owner = info[kCGWindowOwnerName as String] as? String
            if owner == "QuickLookUIService" {
                return true
            }
        }
        return false
    }

    private func isFocusedElementTextInput() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return false
        }
        let element = focused as! AXUIElement
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String else {
            return false
        }
        return role == kAXTextFieldRole as String
            || role == kAXTextAreaRole as String
            || role == "AXSearchField"
            || role == kAXComboBoxRole as String
    }
}
