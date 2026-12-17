import AgentGlanceCore
import AppKit
import Carbon.HIToolbox
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let focuser = SessionFocuser()
    let updates = UpdateChecker()
    private var pinning = false
    private(set) var panel: FloatingPanel!
    private(set) var statusItem: StatusItemController!
    private var panelMoveObserver: NSObjectProtocol?
    private var secondLaunchObserver: NSObjectProtocol?
    /// Set while uninstalling: quitting then must not write anything back.
    var uninstalling = false

    /// A `swift run` build has no bundle, so no helper to point hooks at: it never installs them.
    var isAppBundle: Bool { AppSettings.isAppBundle }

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
            onToggleCompact: { [weak self] in self?.setCompact(!AppSettings.compactView) },
            // After the click is handled: the question is a modal alert.
            onConnect: { [weak self] in DispatchQueue.main.async { self?.connect() } }
        ))
        panel.orderFrontRegardless()
        panelMoveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.savePosition() }
        }
        statusItem = StatusItemController(model: model, app: self)
        applyShortcuts()
        observeSecondLaunch()
        updates.onFound = { [weak self] _ in self?.statusItem?.refresh() }
        if isAppBundle {
            // Nothing is touched before the user has seen where the app runs from and agreed.
            guard LaunchAlerts.confirmLocation() else {
                NSApp.terminate(nil)
                return
            }
            ensureHooks()
        }
        updates.scheduleAutomatic()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if uninstalling {
            // Anything AppKit saved on the way out goes too.
            UserDefaults.standard.removePersistentDomain(forName: Uninstaller.defaultsDomain)
            return
        }
        model.stop()
    }

    /// Opening the app again (Finder, Spotlight, the Dock) while it runs shows the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    // MARK: - Panel

    var panelVisible: Bool { panel?.isVisible == true }

    func togglePanel() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    func showPanel() {
        panel?.orderFrontRegardless()
    }

    /// A notice that doesn't follow a click in the panel (from the menu, at launch): the panel
    /// shows and its list opens while the notice is up.
    func announce(_ text: String, seconds: Double = 6) {
        showPanel()
        model.showNotice(text, seconds: seconds, reveal: true)
    }

    func setCompact(_ compact: Bool) {
        AppSettings.compactView = compact
        model.compactView = compact
    }

    // MARK: - Second copy

    /// Another copy of the app was opened and quit at once (main.swift): show this one, and if
    /// that copy is another build, say how to switch to it.
    private func observeSecondLaunch() {
        secondLaunchObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(SecondLaunch.notificationName), object: nil, queue: .main
        ) { [weak self] note in
            let path = note.object as? String
            let version = note.userInfo?[SecondLaunch.versionKey] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                let own = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                if let notice = SecondLaunch.notice(otherPath: path, otherVersion: version,
                                                    ownPath: Bundle.main.bundlePath, ownVersion: own) {
                    self.announce(notice, seconds: 8)
                } else {
                    self.showPanel()
                }
            }
        }
    }

    // MARK: - Keyboard shortcuts

    private var shortcutIds: [UInt32] = []
    private var warnedShortcutTaken = false

    /// ⌥⌘A and ⌥⌘N, registered while "Keyboard shortcuts" is on. One another app already holds
    /// is reported once per launch.
    func applyShortcuts() {
        shortcutIds.forEach(HotKeys.shared.unregister)
        shortcutIds = []
        guard AppSettings.keyboardShortcuts else { return }
        let toggle = HotKeys.shared.register(keyCode: kVK_ANSI_A, modifiers: cmdKey | optionKey) { [weak self] in self?.togglePanel() }
        let jump = HotKeys.shared.register(keyCode: kVK_ANSI_N, modifiers: cmdKey | optionKey) { [weak self] in self?.jumpToNextWaiting() }
        shortcutIds = [toggle, jump].filter { $0 != 0 }
        let taken = [toggle == 0 ? "⌥⌘A" : nil, jump == 0 ? "⌥⌘N" : nil].compactMap { $0 }
        if !taken.isEmpty && !warnedShortcutTaken {
            warnedShortcutTaken = true
            announce("\(taken.joined(separator: " and ")) \(taken.count == 1 ? "is" : "are") already used by another app, so Agent Glance can't use \(taken.count == 1 ? "it" : "them").")
        }
    }

    func setKeyboardShortcuts(_ on: Bool) {
        AppSettings.keyboardShortcuts = on
        applyShortcuts()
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
        Task {
            let outcome = await focuser.open(session)
            if outcome == .ended, let command = DeepLinks.resumeCommand(for: session.key) {
                let alert = NSAlert()
                alert.messageText = "Resume in Terminal?"
                alert.informativeText = "No desktop link is available. Run this in the project folder to resume the session.\n\n" + command
                alert.addButton(withTitle: "Copy Command")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate()
                if alert.runModal() == .alertFirstButtonReturn { MessageSender.copy(command) }
            } else if session.key.source == .cloud, outcome == .hostNotFound {
                model.showNotice("Couldn’t open this cloud session in Claude or your browser.")
            } else if let notice = outcome.notice {
                model.showNotice(notice)
            }
        }
    }

    /// Command-click: the session in a window of its own that stays on top. That window is the
    /// Claude app's own pop-out (see `ClaudePopout`); where that can't be done the session opens
    /// the normal way and a notice says why.
    func pin(_ session: Session) {
        guard session.key.source != .codex else {
            focus(session)
            model.showNotice("Codex has no pop-out Agent Glance can open.")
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
            if outcome == .notListed || outcome == .appNotRunning || outcome == .controlsNotFound {
                // Not in the sidebar as it stands (or no session rows showing at all), or Claude
                // isn't running: show the session in the main window (which starts Claude and
                // lists it) and try once more. The second attempt's result decides the notice.
                let wasRunning = outcome != .appNotRunning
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
    private var preparingDictation: Task<Void, Never>?
    private var finishingDictation = false

    /// Mic button: starts dictating into the session, or, on the recording row, finishes and sends.
    func dictate(into session: Session?) {
        guard !finishingDictation else { return }
        if let session, model.dictatingKey == session.key {
            finishDictation()
            return
        }
        guard let session, session.state != .ended else {
            model.showNotice("No session to dictate into yet.")
            return
        }
        cancelDictation()
        model.dictatingKey = session.key
        model.transcript = ""
        dictation.onTranscript = { [weak self] text in self?.model.transcript = text }
        beginKeyboardCapture()
        preparingDictation = Task {
            guard !Task.isCancelled else { return }
            do {
                try await dictation.start(for: session.key)
            } catch {
                guard !Task.isCancelled else { return }
                cancelDictation()
                model.showNotice(error.localizedDescription)
            }
        }
    }

    private func finishDictation() {
        guard !finishingDictation, let key = model.dictatingKey else { return }
        finishingDictation = true
        preparingDictation?.cancel()
        endKeyboardCapture()
        Task {
            defer { finishingDictation = false }
            let text = await dictation.finish()
            guard !uninstalling, model.dictatingKey == key else { return }
            let session = model.store.sessions.first { $0.key == key }
            endDictationUI()
            guard !text.isEmpty else {
                model.showNotice("Nothing to send.")
                return
            }
            guard let session, session.state != .ended else {
                MessageSender.copy(text)
                model.showNotice("That session ended. Text copied.")
                return
            }
            if let notice = await MessageSender(focuser: focuser).send(text, to: session) {
                model.showNotice(notice)
            }
        }
    }

    private func cancelDictation() {
        preparingDictation?.cancel()
        preparingDictation = nil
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

    /// The stable helper the hooks run (see `HookHelper`): its path never changes, so neither
    /// does the hook command when the app is moved or updated.
    static var helperPath: String { Paths.helperDir.appendingPathComponent(HookHelper.fileName).path }

    func installer(_ source: Source) -> HookInstaller? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let command = HookInstaller.command(helperPath: Self.helperPath, source: source)
        return switch source {
        case .claude: HookInstaller(settingsURL: home.appendingPathComponent(".claude/settings.json"),
                                    command: command, events: HookInstaller.claudeEvents)
        case .codex: HookInstaller(settingsURL: home.appendingPathComponent(".codex/hooks.json"),
                                   command: command, events: HookInstaller.codexEvents)
        case .cloud: nil
        }
    }

    /// Whether the source's hooks are exactly what this version installs and the helper they
    /// run is in place (nil for cloud).
    func hooksCurrent(_ source: Source) -> Bool? {
        guard let installer = installer(source) else { return nil }
        return installer.isCurrent() && FileManager.default.isExecutableFile(atPath: Self.helperPath)
    }

    /// Copies the bundled helper to its stable path (only rewritten when it changed).
    private func installHelper() throws {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(HookHelper.fileName)")
        do {
            try HookHelper.install(from: bundled)
        } catch {
            Log.hooks.error("Couldn't install the hook helper: \(error.localizedDescription, privacy: .public)")
            throw HelperError(underlying: error)
        }
    }

    private struct HelperError: LocalizedError {
        let underlying: Error
        var errorDescription: String? { "couldn't install its hook helper (\(underlying.localizedDescription))" }
    }

    /// At launch: asks the first-run question if it hasn't been answered, otherwise keeps the
    /// enabled sources' hooks current. Hooks written by an older version point into the app
    /// bundle; they aren't current, so this rewrites them to the stable helper.
    private func ensureHooks() {
        guard AppSettings.consentRecorded else {
            connect()
            return
        }
        installEnabledHooks()
    }

    private func installEnabledHooks() {
        let wanted = Source.allCases.filter { $0.usesHooks && model.enabledSources.contains($0) }
        guard !wanted.isEmpty else { return }
        // Codex asks to trust hooks whose command changed; say so once, when ours move.
        let codexMoving = wanted.contains(.codex) && !AppSettings.codexRetrustNoticeShown
            && installer(.codex).map { $0.isInstalled() && !$0.isCurrent() } == true
        for source in wanted { setSource(source, enabled: true) }
        if codexMoving && hooksCurrent(.codex) == true {
            AppSettings.codexRetrustNoticeShown = true
            announce("Agent Glance's Codex hooks moved to a permanent place. Codex may ask you to trust them again: approve them in Codex.", seconds: 12)
        }
    }

    /// The first-run question, also behind "Connect…" in the empty panel. "Not now" records the
    /// answer with everything off and writes no files. A `swift run` build records the answer
    /// too, but leaves the hook sources as they are (it follows the installed app's hooks).
    func connect() {
        let choice = ConsentPrompt.run()
        AppSettings.recordConsent()
        model.consentRecorded = true
        guard let choice else {
            for source in Source.allCases where isAppBundle || !source.usesHooks {
                AppSettings.setEnabled(source, false)
                model.enabledSources.remove(source)
            }
            model.setCloud(enabled: false)
            model.setUsageLimits(false)
            AppSettings.checkForUpdates = false
            updates.scheduleAutomatic()
            return
        }
        if isAppBundle {
            for source in Source.allCases where source.usesHooks {
                setSource(source, enabled: choice.sources.contains(source))
            }
        } else {
            model.showNotice("Hooks can only be installed from Agent Glance.app. Your other choices were saved.")
        }
        setSource(.cloud, enabled: choice.sources.contains(.cloud))
        model.setUsageLimits(choice.usageLimits)
        AppSettings.checkForUpdates = choice.checkForUpdates
        updates.scheduleAutomatic()
    }

    func setSource(_ source: Source, enabled: Bool) {
        guard let installer = installer(source) else {
            AppSettings.setEnabled(source, enabled)
            if enabled { model.enabledSources.insert(source) } else { model.enabledSources.remove(source) }
            model.setCloud(enabled: enabled)
            return
        }
        do {
            if enabled {
                guard isAppBundle else {
                    model.showNotice("Hooks can only be installed from Agent Glance.app.")
                    return
                }
                try installHelper()
                if !installer.isCurrent() { try installer.install() }
            } else {
                try installer.uninstall()
            }
            AppSettings.setEnabled(source, enabled)
            if enabled { model.enabledSources.insert(source) } else { model.enabledSources.remove(source) }
        } catch HookInstallerError.malformedSettings {
            Log.hooks.error("Refused to change \(source.rawValue, privacy: .public) settings: not the JSON shape expected")
            announce("Couldn't update \(Theme.sourceName(source)) settings: \(Self.displayPath(installer.settingsURL)) isn't valid JSON.")
        } catch {
            Log.hooks.error("Couldn't update \(source.rawValue, privacy: .public) hooks: \(error.localizedDescription, privacy: .public)")
            announce("Couldn't update \(Theme.sourceName(source)) settings: \(error.localizedDescription)")
        }
    }

    /// A path under the home folder written with `~`.
    static func displayPath(_ url: URL) -> String {
        DebugInfo.tilde(url.path, home: NSHomeDirectory())
    }

    /// Uninstalling: hides everything and stops each part that could still write a file or a
    /// preference, so nothing comes back after the uninstaller deletes them.
    func shutDownForUninstall() {
        uninstalling = true
        AppSettings.writesSuppressed = true
        if let panelMoveObserver { NotificationCenter.default.removeObserver(panelMoveObserver) }
        if let secondLaunchObserver { DistributedNotificationCenter.default().removeObserver(secondLaunchObserver) }
        panelMoveObserver = nil
        secondLaunchObserver = nil
        cancelDictation()
        shortcutIds.forEach(HotKeys.shared.unregister)
        shortcutIds = []
        updates.stop()
        panel?.orderOut(nil)
        statusItem?.remove()
        model.stop(save: false)
    }

    // MARK: - Launch at login

    var launchesAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func toggleLaunchAtLogin() {
        do {
            if launchesAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            Log.app.error("Launch at login change failed: \(error.localizedDescription, privacy: .public)")
            announce("Couldn't change launch at login.")
        }
    }
}
