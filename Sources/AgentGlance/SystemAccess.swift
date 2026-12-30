import AppKit
import ApplicationServices

/// The Accessibility permission (for driving the Claude app's pop-out), asked for the moment
/// ⌘-click is first used rather than at launch.
@MainActor
enum AccessibilityPermission {
    /// macOS shows its request at most once per launch from here; after that, only our notice.
    private static var promptedThisLaunch = false

    /// True when granted. When it isn't, the first call this launch shows macOS's request.
    static func isGranted() -> Bool {
        let prompt = !promptedThisLaunch
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        let granted = AXIsProcessTrustedWithOptions(options)
        if !granted && prompt { promptedThisLaunch = true }
        return granted
    }
}

/// Copies text for the user to paste. The clipboard is only ever written, never read.
@MainActor
enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
