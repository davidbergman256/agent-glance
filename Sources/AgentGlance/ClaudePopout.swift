import AgentGlanceCore
import AppKit
import ApplicationServices

/// Opens a session in the Claude app's own pop-out window and turns on that window's "Keep
/// window on top".
///
/// macOS lets only the app that owns a window change its level, and the Claude app has no link
/// that opens a session popped out, so this drives the app the way a person would, through
/// Accessibility: the session's menu in the sidebar, Open in → New window, then the pin in the
/// new window's title bar. It depends on the Claude app's English labels; when one is missing
/// it stops and reports which step failed, and the caller opens the session the normal way.
///
/// Keys go to the Claude app only, and only while the control they are meant for has the
/// keyboard focus there, so a key can never land in a prompt.
enum ClaudePopout {
    enum Outcome: Equatable, Sendable {
        case pinned
        /// The window is open, but its pin could not be turned on.
        case opened
        /// The session is not listed in the app's main window right now (or the app has no
        /// window open).
        case notListed
        /// The Claude app isn't running.
        case appNotRunning
        /// Agent Glance isn't allowed to use Accessibility.
        case needsAccessibility
        /// The app's sidebar rows or menu items weren't where they should be: the app is in
        /// another language, its sidebar is hidden, or a new version changed them.
        case controlsNotFound
        case failed(String)
    }

    /// The notice for `.controlsNotFound`.
    static let controlsNotFoundNotice =
        "Couldn't find Claude's session controls. ⌘-click needs the Claude app in English, with its sidebar showing."

    private static let mainTitle = "Claude"
    private static let pinLabel = "Keep window on top"
    private static let openInLabel = "Open in"
    private static let newWindowLabel = "New window"
    private static var rowPrefix: String { "More options for " }

    private enum Key: CGKeyCode { case `return` = 36, space = 49, escape = 53, right = 124, down = 125 }

    /// Blocks for up to several seconds: call it off the main thread.
    static func open(title: String) -> Outcome {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: DeepLinks.bundleId(.claude)).first else {
            return .appNotRunning
        }
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 2)

        // Already popped out: bring that window forward and make sure it is pinned.
        if let existing = popout(titled: title, in: root) {
            AXUIElementPerformAction(existing.window, kAXRaiseAction as CFString)
            return pin(existing, root: root, pid: pid)
        }

        guard let main = AX.children(root, kAXWindowsAttribute).first(where: { AX.string($0, kAXTitleAttribute) == mainTitle }) else {
            return .notListed
        }
        guard let row = AX.find(in: main, roles: ["AXPopUpButton"], match: { $0 == rowPrefix + title }).first else {
            // No row at all under the English label means the labels, not the session, are missing.
            let anyRow = !AX.find(in: main, roles: ["AXPopUpButton"], match: { $0.hasPrefix(rowPrefix) }).isEmpty
            return anyRow ? .notListed : .controlsNotFound
        }
        // The row's context menu opens with the keyboard focus on its first item, "Open in".
        AXUIElementPerformAction(row.element, kAXShowMenuAction as CFString)
        guard wait(1.2, until: { focus(root)?.role == "AXMenuItem" }) else {
            closeMenu(root: root, pid: pid)
            return .failed("Claude's session menu didn't open.")
        }
        guard wait(0.4, until: { focus(root)?.label == openInLabel }) else {
            closeMenu(root: root, pid: pid)
            return .controlsNotFound
        }
        guard press(.right, on: openInLabel, root: root, pid: pid),
              wait(1.2, until: { focus(root).map { $0.role == "AXMenuItem" && $0.label != openInLabel } ?? false }) else {
            closeMenu(root: root, pid: pid)
            return .failed("Claude's Open in menu didn't open.")
        }
        var steps = 0
        while let item = focus(root), item.role == "AXMenuItem", item.label != newWindowLabel, steps < 8 {
            guard press(.down, on: item.label, root: root, pid: pid) else { break }
            _ = wait(0.4, until: { focus(root)?.label != item.label })
            steps += 1
        }
        guard press(.return, on: newWindowLabel, root: root, pid: pid) else {
            closeMenu(root: root, pid: pid)
            return .controlsNotFound
        }
        var opened: Popout?
        guard wait(5, until: { opened = popout(titled: title, in: root); return opened != nil }), let opened else {
            return .failed("Claude didn't open the new window.")
        }
        return pin(opened, root: root, pid: pid)
    }

    // MARK: - The pop-out window

    private struct Popout {
        let window: AXUIElement
        let pin: AXUIElement
    }

    /// A pop-out is a window named after its session that has the pin in its title bar.
    private static func popout(titled title: String, in root: AXUIElement) -> Popout? {
        for window in AX.children(root, kAXWindowsAttribute) where AX.string(window, kAXTitleAttribute) == title {
            if let pin = AX.find(in: window, roles: ["AXCheckBox", "AXButton"], limit: 4000, match: { $0 == pinLabel }).first {
                return Popout(window: window, pin: pin.element)
            }
        }
        return nil
    }

    /// Turns the pin on unless it already is. The window's level is the proof: the pin's own
    /// state is not exposed.
    private static func pin(_ popout: Popout, root: AXUIElement, pid: pid_t) -> Outcome {
        var level: Int?
        _ = wait(1.5, until: { level = windowLevel(popout.window, pid: pid); return level != nil })
        guard let level else { return .opened }
        if level != 0 { return .pinned }
        AXUIElementSetAttributeValue(popout.pin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard wait(1, until: { focusedElement(root).map { CFEqual($0, popout.pin) } ?? false }) else { return .opened }
        post(.space, to: pid)
        return wait(1.5, until: { (windowLevel(popout.window, pid: pid) ?? 0) != 0 }) ? .pinned : .opened
    }

    /// The window-server level of an Accessibility window, found by its frame (0 is a normal
    /// window, higher floats). Nil when it can't be matched.
    private static func windowLevel(_ window: AXUIElement, pid: pid_t) -> Int? {
        guard let frame = AX.frame(window) else { return nil }
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in all where (info[kCGWindowOwnerPID as String] as? pid_t) == pid {
            guard let dict = info[kCGWindowBounds as String], let bounds = CGRect(dictionaryRepresentation: dict as! CFDictionary),
                  abs(bounds.minX - frame.minX) < 2, abs(bounds.minY - frame.minY) < 2,
                  abs(bounds.width - frame.width) < 2, abs(bounds.height - frame.height) < 2 else { continue }
            return info[kCGWindowLayer as String] as? Int
        }
        return nil
    }

    // MARK: - Focus and keys

    private static func focusedElement(_ root: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func focus(_ root: AXUIElement) -> (role: String, label: String)? {
        focusedElement(root).map { (AX.string($0, kAXRoleAttribute), AX.label($0)) }
    }

    /// Sends the key only if the menu item with this label has the focus right now.
    private static func press(_ key: Key, on label: String, root: AXUIElement, pid: pid_t) -> Bool {
        guard let item = focus(root), item.role == "AXMenuItem", item.label == label else { return false }
        post(key, to: pid)
        return true
    }

    private static func closeMenu(root: AXUIElement, pid: pid_t) {
        var tries = 0
        while focus(root)?.role == "AXMenuItem", tries < 3 {
            post(.escape, to: pid)
            usleep(250_000)
            tries += 1
        }
    }

    private static func post(_ key: Key, to pid: pid_t) {
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: key.rawValue, keyDown: down)?.postToPid(pid)
            usleep(30_000)
        }
    }

    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if done() { return true }
            if Date() >= deadline { return false }
            usleep(60_000)
        }
    }
}

/// Small readers over the Accessibility API.
enum AX {
    struct Node {
        let element: AXUIElement
        let role: String
        let label: String
    }

    static func children(_ element: AXUIElement, _ attribute: String = kAXChildrenAttribute) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return value as? String ?? ""
    }

    /// The element's title, or its description when it has no title (web controls).
    static func label(_ element: AXUIElement) -> String {
        let title = string(element, kAXTitleAttribute)
        return title.isEmpty ? string(element, kAXDescriptionAttribute) : title
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// Depth-first search for elements with one of these roles whose label passes `match`.
    /// Text and images are not descended into; `limit` caps the elements visited.
    static func find(in root: AXUIElement, roles: Set<String>, limit: Int = 20000, first: Bool = true,
                     match: (String) -> Bool) -> [Node] {
        var found: [Node] = []
        var stack = [root]
        var visited = 0
        while let element = stack.popLast(), visited < limit {
            visited += 1
            let role = string(element, kAXRoleAttribute)
            if roles.contains(role) {
                let label = label(element)
                if match(label) {
                    found.append(Node(element: element, role: role, label: label))
                    if first { return found }
                }
            }
            if role == "AXStaticText" || role == "AXImage" { continue }
            stack.append(contentsOf: children(element).reversed())
        }
        return found
    }
}
