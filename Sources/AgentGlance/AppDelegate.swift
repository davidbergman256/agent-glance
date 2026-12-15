import AgentGlanceCore
import AppKit
import Carbon.HIToolbox
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let focuser = SessionFocuser()
    private var pinning = false
    private var panel: FloatingPanel!
    private var statusItem: StatusItemController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        BackgroundCursor.enable()
        panel = FloatingPanel(content: PanelView(
            model: model,
            onFocus: { [weak self] session in
                // Command-click pins the session in a window of its own; a plain click opens it.
                if NSEvent.modifierFlags.contains(.command) { self?.pin(session) } else { self?.focus(session) }
            },
            onClose: { [weak self] session in self?.model.dismiss(session.key) },
            onMic: { [weak self] session in self?.dictate(into: session) },
            onSize: { [weak self] size in self?.panel?.fit(size) },
            onToggleCompact: { [weak self] in self?.setCompact(!AppSettings.compactView) }
        ))
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.savePosition() }
        }
        statusItem = StatusItemController(model: model, app: self)
        HotKeys.shared.register(keyCode: kVK_ANSI_A, modifiers: cmdKey | optionKey) { [weak self] in self?.togglePanel() }
        HotKeys.shared.register(keyCode: kVK_ANSI_N, modifiers: cmdKey | optionKey) { [weak self] in self?.jumpToNextWaiting() }
        ensureHooks()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.stop()
    }

    // MARK: - Panel

    var panelVisible: Bool { panel?.isVisible == true }

    func togglePanel() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    func setCompact(_ compact: Bool) {
        AppSettings.compactView = compact
        model.compactView = compact
    }

    // MARK: - Rows

    private var lastJump: (key: SessionKey, at: Date)?

    /// ⌥⌘N: opens the session that has waited on you longest; pressed again within a minute it
    /// moves on to the next waiting one, cycling. With nothing waiting, the latest finished one.
    func jumpToNextWaiting() {
        let recent = lastJump.flatMap { Date().timeIntervalSince($0.at) < 60 ? $0.key : nil }
        guard let session = model.store.nextAttention(after: recent) else {
            model.showNotice("Nothing is waiting on you.")
            return
        }
        lastJump = (session.key, Date())
        focus(session)
    }

    /// Opens the session. The row stays: only its close button (or a restart) removes it.
    func focus(_ session: Session) {
        if session.key.source == .cloud {
            focuser.openCloud(session)
            return
        }
        Task {
            let verified = await focuser.focus(session)
            if !verified { model.showNotice("Opened \(Theme.sourceName(session.key.source)), but couldn't confirm the session.") }
        }
    }

    /// Command-click: the session in a window of its own that stays on top. That window is the
    /// Claude app's own pop-out (see `ClaudePopout`); where that can't be done the session opens
    /// the normal way and a notice says why.
    func pin(_ session: Session) {
        guard session.key.source != .codex else {
            focus(session)
            model.showNotice("Codex has no pop-out Agent Glance can open. Opened it in Codex.")
            return
        }
        guard !pinning else { return }
        pinning = true
        let title = session.title
        Task {
            defer { pinning = false }
            // Opens the session where it is and says why it wasn't popped out, followed by what
            // opening it found (so the notice never claims more than happened).
            @MainActor func openInstead(_ why: String) async {
                let opened = await focuser.open(session)
                model.showNotice([why, opened.notice].compactMap { $0 }.joined(separator: " "))
            }
            // Only a session the Claude app holds has a window there to pop out.
            if let why = await focuser.popoutUnavailable(session) {
                await openInstead(why)
                return
            }
            // Driving the Claude app needs Accessibility; this is when it is first needed.
            guard AccessibilityPermission.isGranted() else {
                await openInstead(PermissionHelp.accessibility)
                return
            }
            var outcome = await Task.detached(priority: .userInitiated) { ClaudePopout.open(title: title) }.value
            if outcome == .notListed || outcome == .appNotRunning {
                // Not in the sidebar as it stands, or Claude isn't running: show the session in
                // the main window (which starts Claude and lists it) and try once more.
                let wasRunning = outcome == .notListed
                _ = await focuser.open(session)
                try? await Task.sleep(for: .seconds(wasRunning ? 1.5 : 3))
                outcome = await Task.detached(priority: .userInitiated) { ClaudePopout.open(title: title) }.value
            }
            switch outcome {
            case .pinned: break
            case .opened: model.showNotice("Opened in its own window. Couldn't pin it: use the pin in its title bar.")
            case .notListed: model.showNotice("Couldn't find \(title) in Claude's sidebar to pop it out.")
            case .appNotRunning: model.showNotice("Claude didn't open, so \(title) couldn't be popped out.")
            case .needsAccessibility: await openInstead(PermissionHelp.accessibility)
            case .controlsNotFound: await openInstead(ClaudePopout.controlsNotFoundNotice)
            case .failed(let why): await openInstead(why)
            }
        }
    }

    // MARK: - Dictation

    private let dictation = Dictation()

    /// Mic button: starts dictating into the session, or, on the recording row, finishes and sends.
    func dictate(into session: Session?) {
        guard let session else {
            model.showNotice("No session to dictate into yet.")
            return
        }
        if model.dictatingKey == session.key {
            finishDictation()
            return
        }
        dictation.cancel()
        model.dictatingKey = session.key
        model.transcript = ""
        dictation.onTranscript = { [weak self] text in self?.model.transcript = text }
        beginKeyboardCapture()
        Task {
            do {
                try await dictation.start(for: session.key)
            } catch {
                endDictationUI()
                model.showNotice(error.localizedDescription)
            }
        }
    }

    private func finishDictation() {
        guard let key = model.dictatingKey else { return }
        endKeyboardCapture()
        Task {
            let text = await dictation.finish()
            let session = model.store.sessions.first { $0.key == key }
            endDictationUI()
            guard let session else {
                if !text.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                model.showNotice("That session ended. Text copied.")
                return
            }
            if let notice = await MessageSender(focuser: focuser).send(text, to: session) {
                model.showNotice(notice)
            }
        }
    }

    private func cancelDictation() {
        dictation.cancel()
        endDictationUI()
    }

    private func endDictationUI() {
        endKeyboardCapture()
        model.dictatingKey = nil
        model.transcript = ""
    }

    private var dictationKeys: [UInt32] = []

    /// While dictating, Return/Enter send and Esc cancels, whichever app is in front: they're
    /// claimed as global shortcuts for the duration and released the moment dictation ends.
    private func beginKeyboardCapture() {
        guard dictationKeys.isEmpty else { return }
        let keys = HotKeys.shared
        dictationKeys = [
            keys.register(keyCode: kVK_Return) { [weak self] in self?.finishDictation() },
            keys.register(keyCode: kVK_ANSI_KeypadEnter) { [weak self] in self?.finishDictation() },
            keys.register(keyCode: kVK_Escape) { [weak self] in self?.cancelDictation() },
        ]
    }

    private func endKeyboardCapture() {
        dictationKeys.forEach(HotKeys.shared.unregister)
        dictationKeys = []
    }

    // MARK: - Hooks

    /// Hook command for a source. Quoted because the bundle path contains a space.
    func hookCommand(_ source: Source) -> String {
        "'\(Bundle.main.bundlePath)/Contents/MacOS/agent-glance-hook' --source \(source.rawValue)"
    }

    func installer(_ source: Source) -> HookInstaller? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return switch source {
        case .claude: HookInstaller(settingsURL: home.appendingPathComponent(".claude/settings.json"),
                                    command: hookCommand(.claude), events: HookInstaller.claudeEvents)
        case .codex: HookInstaller(settingsURL: home.appendingPathComponent(".codex/hooks.json"),
                                   command: hookCommand(.codex), events: HookInstaller.codexEvents)
        case .cloud: nil
        }
    }

    /// Asks once before touching the agents' settings; afterwards keeps enabled sources installed.
    private func ensureHooks() {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }  // `swift run` builds: don't install
        if !AppSettings.hooksConsentAsked {
            AppSettings.hooksConsentAsked = true
            let alert = NSAlert()
            alert.messageText = "Connect Claude Code and Codex?"
            alert.informativeText = """
            Agent Glance adds small hooks to ~/.claude/settings.json and ~/.codex/hooks.json so it can see \
            when a session is working, waiting for you, or done. Your other settings stay as they are, \
            and you can remove the hooks from the menu at any time. Codex will ask you to trust the hooks once.
            """
            alert.addButton(withTitle: "Connect")
            alert.addButton(withTitle: "Not now")
            NSApp.activate()
            if alert.runModal() != .alertFirstButtonReturn {
                for source in Source.allCases where source.usesHooks { setSource(source, enabled: false) }
                return
            }
        }
        for source in Source.allCases where source.usesHooks && model.enabledSources.contains(source) {
            setSource(source, enabled: true)
        }
    }

    func setSource(_ source: Source, enabled: Bool) {
        guard let installer = installer(source) else {
            AppSettings.setEnabled(source, enabled)
            if enabled { model.enabledSources.insert(source) } else { model.enabledSources.remove(source) }
            model.setCloud(enabled: enabled)
            return
        }
        do {
            if enabled { if !installer.isInstalled() { try installer.install() } } else { try installer.uninstall() }
            AppSettings.setEnabled(source, enabled)
            if enabled { model.enabledSources.insert(source) } else { model.enabledSources.remove(source) }
        } catch {
            model.showNotice("Couldn't update \(Theme.sourceName(source)) settings: the file isn't valid JSON.")
        }
    }

    // MARK: - Launch at login

    var launchesAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func toggleLaunchAtLogin() {
        do {
            if launchesAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            model.showNotice("Couldn't change launch at login.")
        }
    }
}
