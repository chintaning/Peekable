import AppKit
import Foundation

enum FinderSelectionResult: Sendable {
    case selected(URL)
    case empty
    case permissionDenied
}

/// Reads the currently selected folder or archive in Finder using AppleScript.
@MainActor
enum FinderBridge {
    static func currentSelection(allowQuickLookHost: Bool = false) -> FinderSelectionResult {
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let isFinder = frontBundle == "com.apple.finder"
        let isQuickLook = allowQuickLookHost && frontBundle == "com.apple.quicklook.QuickLookUIService"
        guard isFinder || isQuickLook else {
            return .empty
        }

        let source = """
        tell application "Finder"
            set sel to selection
            if (count of sel) > 0 then
                return POSIX path of (item 1 of sel as alias)
            end if
        end tell
        return ""
        """

        guard let script = NSAppleScript(source: source) else {
            return .empty
        }

        var errorInfo: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let code = errorInfo[NSAppleScript.errorNumber] as? Int
            if code == -1743 {
                return .permissionDenied
            }
            return .empty
        }

        guard let path = descriptor.stringValue, !path.isEmpty else {
            return .empty
        }
        return .selected(URL(fileURLWithPath: path))
    }
}
