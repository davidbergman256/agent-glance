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
    static let textRoles: Set<String> = ["AXTextArea", "AXTextField"]

    /// Returns a notice for the panel, or nil when the text was sent.
    func send(_ text: String, to session: Session) async -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Nothing to send." }
        // Codex needs Accessibility to verify its window title before delivery.
        if session.key.source == .codex { _ = AccessibilityPermission.isGranted() }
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
        let bundle = DeepLinks.bundleId(session.key.source)
        let input = Self.focusedInput(in: bundle)
        let decision = DeliveryPlan.decide(text: text, verifiedFrontmost: true,
                                           inputFocused: input != nil, title: session.title)
        switch decision {
        case .copyOnly(let notice):
            Self.copy(text)
            return notice
        case .paste:
            let saved = Self.snapshotClipboard()
            guard let input, let current = Self.focusedInput(in: bundle), CFEqual(input, current),
                  let written = Self.writeTemporary(text) else {
                Self.copy(text)
                return "Couldn't verify the message box. Text copied."
            }
            // A focus change between paste and Return must never submit another app's text.
            let pasted = Self.press(key: 9, flags: .maskCommand, in: input)
            try? await Task.sleep(for: .milliseconds(80))
            let sameInput = Self.focusedInput(in: bundle).map { CFEqual(input, $0) } ?? false
            let sent = pasted && sameInput && NSPasteboard.general.changeCount == written
                && Self.press(key: 36, flags: [], in: input)
            try? await Task.sleep(for: Self.restoreDelay)
            Self.restoreClipboard(saved, ifUnchangedSince: written)
            return sent ? nil : "Couldn’t confirm delivery. Check the message box before sending."
        }
    }

    // MARK: - Accessibility

    static func focusedInput(in bundle: String) -> AXUIElement? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == bundle else { return nil }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let input = focused as! AXUIElement
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(input, kAXRoleAttribute as CFString, &role)
        guard let name = role as? String, textRoles.contains(name) else { return nil }
        return input
    }

    static func press(key: CGKeyCode, flags: CGEventFlags, in input: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(input, &pid) == .success,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            event.postToPid(pid)
        }
        return true
    }

    // MARK: - Clipboard

    /// Copies text for the user to paste: an ordinary copy, which clipboard managers may keep.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Puts text on the clipboard only long enough to paste it, marked so clipboard managers
    /// skip it. Returns the change count right after the write.
    static func writeTemporary(_ text: String) -> Int? {
        let board = NSPasteboard.general
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for marker in ClipboardPolicy.temporaryMarkers { item.setData(Data(), forType: NSPasteboard.PasteboardType(marker)) }
        guard board.writeObjects([item]) else { return nil }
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
