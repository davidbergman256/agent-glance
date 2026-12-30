import AgentGlanceCore
import AppKit

/// The first-run question (also behind "Connect…" in the empty panel): one alert whose
/// checkboxes say what Agent Glance may do. Everything that reads a login or talks to a server
/// starts unchecked; the agents are checked when they are found on this Mac.
@MainActor
enum ConsentPrompt {
    struct Choice {
        var sources: Set<Source>
        var usageLimits: Bool
        var checkForUpdates: Bool
    }

    static let claudeAppId = "com.anthropic.claudefordesktop"
    static let codexAppId = "com.openai.codex"

    /// Nil for "Not now".
    static func run() -> Choice? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let claude = option("Claude Code", caption: "Adds hooks to ~/.claude/settings.json.",
                            on: found(home.appendingPathComponent(".claude"), app: claudeAppId))
        let codex = option("Codex", caption: "Adds hooks to ~/.codex/hooks.json and follows open local session logs.",
                           on: found(home.appendingPathComponent(".codex"), app: codexAppId))
        let usage = option("Show plan usage limits", caption: """
            Reads your Claude and Codex login on this Mac and asks api.anthropic.com and chatgpt.com \
            for your usage. These endpoints are unofficial.
            """, on: AppSettings.showUsageLimits)
        let cloud = option("Follow cloud sessions", caption: """
            Reads your Claude and Codex login on this Mac and asks api.anthropic.com and \
            codex-cloud-backend.chatgpt.com for your cloud sessions. These endpoints are unofficial.
            """, on: AppSettings.isEnabled(.cloud) && AppSettings.consentRecorded)
        // Asked again (Connect… later), it keeps the answer the user already gave.
        let updates = option("Check for updates", caption: "Asks GitHub once a day whether a newer version is out.",
                             on: AppSettings.consentRecorded ? AppSettings.checkForUpdates : true)

        let alert = NSAlert()
        alert.messageText = "Connect Agent Glance"
        alert.informativeText = """
        Agent Glance adds small hooks to your agents' settings so it can see when a session is \
        working, waiting for you, or done. Your other settings stay as they are, and you can change \
        any of this from the menu bar later.
        """
        alert.accessoryView = stack([claude, codex, usage, cloud, updates].map(\.view))
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Not now")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        var sources: Set<Source> = []
        if claude.isOn { sources.insert(.claude) }
        if codex.isOn { sources.insert(.codex) }
        if cloud.isOn { sources.insert(.cloud) }
        return Choice(sources: sources, usageLimits: usage.isOn, checkForUpdates: updates.isOn)
    }

    /// The tool's folder exists, or its app is installed.
    private static func found(_ folder: URL, app bundleId: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.path)
            || NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) != nil
    }

    @MainActor private struct Option {
        let box: NSButton
        let view: NSView
        var isOn: Bool { box.state == .on }
    }

    private static let width: CGFloat = 320

    /// A checkbox with a small grey caption under it.
    private static func option(_ title: String, caption: String, on: Bool) -> Option {
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.state = on ? .on : .off
        let label = NSTextField(wrappingLabelWithString: caption)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.preferredMaxLayoutWidth = width - 20
        // The caption lines up with the checkbox's title, not its box.
        let indent = NSStackView(views: [label])
        indent.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        let column = NSStackView(views: [box, indent])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return Option(box: box, view: column)
    }

    private static func stack(_ views: [NSView]) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.layoutSubtreeIfNeeded()
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
        stack.translatesAutoresizingMaskIntoConstraints = true
        return stack
    }
}

/// Alerts shown at launch before anything else.
@MainActor
enum LaunchAlerts {
    /// When the app runs translocated or from outside an Applications folder: explains how to
    /// move it. Returns false when the user chose Quit. Running from elsewhere still works (the
    /// hooks use a stable copy of the helper), but Launch at login and the privacy grants stick
    /// to the app's path, so a translocated copy loses them on every launch. Outside
    /// Applications but not translocated (a build folder), "Don't ask again" is offered.
    static func confirmLocation() -> Bool {
        let path = Bundle.main.bundlePath
        guard AppLocation.shouldSuggestMove(bundlePath: path) else { return true }
        let translocated = AppLocation.isTranslocated(bundlePath: path)
        guard translocated || !AppSettings.skipMoveAlert else { return true }
        let alert = NSAlert()
        alert.messageText = "Move Agent Glance to Applications"
        alert.informativeText = (translocated
            ? "macOS is running Agent Glance from a temporary copy, because it was opened where it was downloaded. "
            : "Agent Glance is running from outside the Applications folder. ")
            + """
            Quit, drag Agent Glance into your Applications folder, and open it from there, so \
            Launch at login and the permissions you grant it keep working.
            """
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Continue Anyway")
        alert.showsSuppressionButton = !translocated
        NSApp.activate()
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { AppSettings.skipMoveAlert = true }
        return answer != .alertFirstButtonReturn
    }
}
