import AgentGlanceCore
import AppKit
import ApplicationServices

/// Brings a session to the front with its deep link, then checks it really is the one showing.
/// The check is what makes dictation safe: text is only ever typed into a verified session.
///
/// A session with no link (a Claude Code CLI session the Claude app doesn't hold) or whose app
/// isn't installed is found through its process instead: the first regular app above it
/// (Terminal, iTerm2, Ghostty, VS Code, Cursor…) is brought forward, and the outcome says that
/// only the app, not the tab, could be chosen.
@MainActor
final class SessionFocuser {
    private var claudeLocalIds: [String: String] = [:]
    static let settle: Duration = .milliseconds(300)
    static let attempts = 12

    /// Opens the session as well as it can and says what happened (`FocusOutcome.notice` is
    /// the honest notice for a click). Gives up checking after ~1.5 s.
    func open(_ session: Session) async -> FocusOutcome {
        if session.key.source == .cloud { return openCloud(session) }
        let source = session.key.source
        let localId = source == .claude ? await claudeLocalId(session.key.id) : nil
        let link = DeepLinks.url(for: session, claudeLocalId: localId)
        let found = host(of: session)
        let hostKind = found.app.map { $0.bundleIdentifier == DeepLinks.bundleId(source) ? FocusRoute.Host.agentApp : .other }
        var route = FocusRoute.choose(hasDeepLink: link != nil, appInstalled: Self.isInstalled(source),
                                      host: hostKind, process: found.process)
        if route == .deepLink, let link {
            if NSWorkspace.shared.open(link) { return await verify(session, claudeLocalId: localId) }
            // The link went nowhere: fall back to what the process tells.
            route = FocusRoute.choose(hasDeepLink: false, appInstalled: false, host: hostKind, process: found.process)
        }
        switch route {
        case .activateHost:
            guard let app = found.app else { return .hostNotFound }
            await Self.activate(app)
            let name = app.localizedName ?? Theme.sourceName(source)
            return hostKind == .agentApp ? .unconfirmed(app: name) : .host(app: name)
        case .nothing(let outcome):
            return outcome
        case .deepLink:
            return .hostNotFound  // unreachable: handled above
        }
    }

    /// Opens the session and returns true once it is verified frontmost. Prefer `open(_:)`,
    /// which also says what happened when it isn't.
    func focus(_ session: Session) async -> Bool {
        await open(session) == .verified
    }

    /// Why ⌘-click can't pop this session out of the Claude app, or nil when it can try: only
    /// a session the Claude app holds (it keeps a record of it) has a window there to pop out.
    func popoutUnavailable(_ session: Session) async -> String? {
        guard session.key.source == .claude else { return "Only sessions in the Claude app can pop out." }
        guard Self.isInstalled(.claude) else { return "Popping a session out needs the Claude app." }
        if let app = host(of: session).app, app.bundleIdentifier != DeepLinks.bundleId(.claude) {
            return "Only sessions in the Claude app can pop out."
        }
        guard await claudeLocalId(session.key.id) != nil else { return "Only sessions in the Claude app can pop out." }
        return nil
    }

    private func verify(_ session: Session, claudeLocalId localId: String?) async -> FocusOutcome {
        if session.key.source == .codex, !AXIsProcessTrusted() || !session.titleIsFinal { return .opened(app: "Codex") }
        try? await Task.sleep(for: Self.settle)  // let the app navigate before checking
        for _ in 0..<Self.attempts {
            if await isFrontmost(session, claudeLocalId: localId) { return .verified }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: DeepLinks.bundleId(session.key.source)).first
        return .unconfirmed(app: running?.localizedName ?? Theme.sourceName(session.key.source))
    }

    func isFrontmost(_ session: Session, claudeLocalId: String?) async -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == DeepLinks.bundleId(session.key.source) else {
            return false
        }
        switch session.key.source {
        case .claude:
            guard let localId = claudeLocalId else { return false }
            let matched = await Task.detached(priority: .userInitiated) {
                ClaudeSessionIndex.isMostRecentlyFocused(localId: localId)
            }.value
            return matched && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == DeepLinks.bundleId(.claude)
        case .codex:
            return codexWindowMatches(session)
        case .cloud:
            return false  // the Claude app keeps no focus record for cloud sessions
        }
    }

    /// Cloud sessions: open in the Claude app when it is installed, else on claude.ai. The link
    /// is exact, but the Claude app keeps no focus record for cloud sessions to check it by.
    @discardableResult
    func openCloud(_ session: Session) -> FocusOutcome {
        let appInstalled = Self.isInstalled(.cloud)
        if appInstalled, let url = DeepLinks.url(for: session, claudeLocalId: nil), NSWorkspace.shared.open(url) {
            return .opened(app: "Claude")
        }
        if let url = DeepLinks.webURL(cloudId: session.key.id), NSWorkspace.shared.open(url) {
            return .opened(app: "your browser")
        }
        return .hostNotFound
    }

    // MARK: - Where a session runs

    static func isInstalled(_ source: Source) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: DeepLinks.bundleId(source)) != nil
    }

    /// The session's process, if it is still the one the hook reported (a pid can be reused once
    /// its process ends, so the start time must match), and the first regular app above it.
    private func host(of session: Session) -> (process: FocusRoute.Process, app: NSRunningApplication?) {
        let process = session.processStatus()
        guard process == .running, let pid = session.pid else { return (process, nil) }
        let found = ProcessAncestry.first(from: pid, parent: ProcessAncestry.parent(of:)) {
            NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular
        }
        return (.running, found.flatMap(NSRunningApplication.init(processIdentifier:)))
    }

    /// Brings an app forward through Launch Services, which a background app like this one may
    /// do (a plain `activate()` from an inactive app can be refused), falling back to `activate()`.
    private static func activate(_ app: NSRunningApplication) async {
        if let url = app.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            let opened: Bool = await withCheckedContinuation { done in
                NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, _ in done.resume(returning: app != nil) }
            }
            if opened { return }
        }
        app.activate()
    }

    private func claudeLocalId(_ cliSessionId: String) async -> String? {
        if let cached = claudeLocalIds[cliSessionId] { return cached }
        let found = await Task.detached(priority: .userInitiated) {
            ClaudeSessionIndex.localId(cliSessionId: cliSessionId)
        }.value
        if let found { claudeLocalIds[cliSessionId] = found }
        return found
    }

    /// Codex has no focus record, so after its (exact) deep link we also read the focused window's
    /// title when Accessibility is granted. A title naming a different thread fails the check.
    private func codexWindowMatches(_ session: Session) -> Bool {
        guard AXIsProcessTrusted(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return false }
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return DeliveryPlan.codexWindowMatches(title as? String, session: session)
    }
}
