import AgentGlanceCore
import AppKit
import os

/// Where swallowed failures are logged (Console, subsystem com.agentglance.app). Never a token,
/// a prompt, a title or a payload.
enum Log {
    static let app = Logger(subsystem: "com.agentglance.app", category: "app")
    static let hooks = Logger(subsystem: "com.agentglance.app", category: "hooks")
}

/// Read the Accessibility grant without prompting.
@MainActor
enum Permissions {
    static let accessibilitySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    static var accessibilityAllowed: Bool { AXIsProcessTrusted() }
}

extension AppDelegate {
    /// The app's own state for a bug report: no tokens, titles, paths of sessions or prompts.
    func debugInfo() -> DebugInfo {
        let bundle = Bundle.main
        var info = DebugInfo()
        info.version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        info.build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        info.commit = bundle.object(forInfoDictionaryKey: "AGGitCommit") as? String ?? ""
        info.bundlePath = bundle.bundlePath
        info.sources = Source.allCases.map {
            DebugInfo.SourceLine(source: $0, enabled: model.enabledSources.contains($0),
                                 hooksCurrent: hooksCurrent($0), lastEventAt: model.lastEventAt[$0])
        }
        info.socketBound = model.serverBound
        info.accessibility = Permissions.accessibilityAllowed ? "allowed" : "not allowed"
        info.settings = AppSettings.summary + [("launchAtLogin", "\(launchesAtLogin)")]
        info.privateAPIAllowed = PrivateAPIPolicy.allowedHere
        info.keychainPaused = Credentials.keychainPaused
        info.usageFailures = model.usagePoller.failures.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { (Theme.sourceName($0.key), $0.value.message) }
        info.cloudProblem = model.enabledSources.contains(.cloud) ? model.cloudProblem : nil
        info.sessionCount = model.store.sessions.count
        return info
    }

    func copyDebugInfo() {
        MessageSender.copy(debugInfo().text)
        announce("Debug info copied. It holds no session titles, prompts or logins.")
    }

    func reportIssue() {
        guard let repo = UpdateChecker.repository else { return }
        NSWorkspace.shared.open(repo.newIssue)
    }

    /// The standard About panel, with credits: the project page, the licence, the notice for
    /// the bundled third-party code, and that this isn't an Anthropic or OpenAI product.
    func showAbout() {
        let body = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        let credits = NSMutableAttributedString()
        func add(_ text: String, _ extra: [NSAttributedString.Key: Any] = [:]) {
            credits.append(NSAttributedString(string: text, attributes: [
                .font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: centered,
            ].merging(extra) { _, new in new }))
        }
        if let repo = UpdateChecker.repository {
            add(repo.page.absoluteString.replacingOccurrences(of: "https://", with: ""), [.link: repo.page])
            add("\n")
        }
        add("Released under the MIT License.\n")
        add("Not affiliated with Anthropic or OpenAI.\n")
        if let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
           let notices = try? String(contentsOf: url, encoding: .utf8) {
            let left = NSMutableParagraphStyle()
            left.alignment = .left
            add("\n" + notices.trimmingCharacters(in: .whitespacesAndNewlines),
                [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: left])
        }
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}
