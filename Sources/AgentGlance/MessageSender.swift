import AgentGlanceCore
import AppKit
import ApplicationServices

/// Delivers dictated text: focus the session, verify it's in front with its message box focused,
/// paste and press Return, then put the user's clipboard back. Anything unverified is only copied,
/// with a notice that says where the session is (or that it couldn't be found).
@MainActor
struct MessageSender {
    let focuser: SessionFocuser
    static let restoreDelay: Duration = .milliseconds(300)
    static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]

    /// Returns a notice for the panel, or nil when the text was sent.
    func send(_ text: String, to session: Session) async -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Nothing to send." }
        let outcome = await focuser.open(session)
        guard outcome == .verified else {
            Self.copy(text)
            return outcome.copiedNotice(title: session.title)
        }
        // Typing needs Accessibility; this is the moment it is first needed, so ask here.
        guard AccessibilityPermission.isGranted() else {
            Self.copy(text)
            return PermissionHelp.accessibility + " Text copied."
        }
        let decision = DeliveryPlan.decide(text: text, verifiedFrontmost: true,
                                           inputFocused: Self.frontmostTextInputFocused(), title: session.title)
        switch decision {
        case .copyOnly(let notice):
            Self.copy(text)
            return notice
        case .paste:
            let saved = Self.snapshotClipboard()
            let written = Self.writeTemporary(text)
            Self.press(key: 9, flags: .maskCommand)  // ⌘V
            try? await Task.sleep(for: .milliseconds(80))
            Self.press(key: 36, flags: [])  // Return
            try? await Task.sleep(for: Self.restoreDelay)
            Self.restoreClipboard(saved, ifUnchangedSince: written)
            return nil
        }
    }

    // MARK: - Accessibility

    /// True when the frontmost app's focused element is a text input. Electron apps (Claude,
    /// Codex) only expose their web content to Accessibility after `AXManualAccessibility` is set.
    static func frontmostTextInputFocused() -> Bool {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused else { return false }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXRoleAttribute as CFString, &role)
        return (role as? String).map(textRoles.contains) ?? false
    }

    static func press(key: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Clipboard

    /// Copies text for the user to paste: an ordinary copy, which clipboard managers may keep.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Puts text on the clipboard only long enough to paste it, marked so clipboard managers
    /// skip it. Returns the change count right after the write.
    static func writeTemporary(_ text: String) -> Int {
        let board = NSPasteboard.general
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for marker in ClipboardPolicy.temporaryMarkers { item.setData(Data(), forType: NSPasteboard.PasteboardType(marker)) }
        board.writeObjects([item])
        return board.changeCount
    }

    /// The clipboard's items, to put back after pasting. Nil for a concealed clipboard (a
    /// password manager's): a secret is never read here, so it can't be written back either.
    static func snapshotClipboard() -> [[NSPasteboard.PasteboardType: Data]]? {
        let items = NSPasteboard.general.pasteboardItems ?? []
        guard !ClipboardPolicy.isConcealed(itemTypes: items.map { $0.types.map(\.rawValue) }) else { return nil }
        return items.map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
    }

    /// Puts the saved clipboard back, unless something was copied since our write (that copy
    /// is the user's now) or there was nothing that may be restored.
    static func restoreClipboard(_ items: [[NSPasteboard.PasteboardType: Data]]?, ifUnchangedSince changeCount: Int) {
        let board = NSPasteboard.general
        guard let items, ClipboardPolicy.shouldRestore(savedTypes: items.map { $0.keys.map(\.rawValue) },
                                                       changeCountAfterWrite: changeCount, changeCountNow: board.changeCount)
        else { return }
        board.clearContents()
        let restored = items.map { entries -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
        }
        if !restored.isEmpty { board.writeObjects(restored) }
    }
}

/// The Accessibility permission (for typing dictated text and driving the Claude app's pop-out),
/// asked for the moment one of those features is first used rather than at launch.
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
