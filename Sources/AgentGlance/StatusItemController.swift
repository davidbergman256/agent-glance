import AgentGlanceCore
import AppKit
import Observation

/// The menu bar item: a row of colored dots mirroring the sessions, plus the app's menu.
@MainActor
final class StatusItemController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model: AppModel
    private weak var app: AppDelegate?
    static let maxDots = 5

    init(model: AppModel, app: AppDelegate) {
        self.model = model
        self.app = app
        super.init()
        item.button?.toolTip = "Agent Glance"
        render()
        observe()
        item.menu = buildMenu()
    }

    // MARK: - Icon

    private func observe() {
        withObservationTracking {
            _ = model.store.sessions
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.render()
                self?.observe()
            }
        }
    }

    private func render() {
        item.button?.image = Self.dotsImage(Array(model.store.sessions.prefix(Self.maxDots)))
    }

    static func dotsImage(_ sessions: [Session]) -> NSImage {
        let dot: CGFloat = 6, gap: CGFloat = 3
        let colors: [NSColor] = sessions.isEmpty ? [.tertiaryLabelColor] : sessions.map { Theme.nsColor($0.state) }
        let rings = sessions.map(\.isHalted)
        let width = CGFloat(colors.count) * dot + CGFloat(colors.count - 1) * gap
        return NSImage(size: NSSize(width: width, height: 16), flipped: false) { _ in
            for (i, color) in colors.enumerated() {
                let rect = NSRect(x: CGFloat(i) * (dot + gap), y: 5, width: dot, height: dot)
                if !rings.isEmpty && rings[i] {
                    NSColor.secondaryLabelColor.setStroke()
                    NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
                } else {
                    color.setFill()
                    NSBezierPath(ovalIn: rect).fill()
                }
            }
            return true
        }
    }

    /// Redraws the icon (for example after an update was found).
    func refresh() { render() }

    /// Takes the item out of the menu bar (uninstalling).
    func remove() {
        NSStatusBar.system.removeStatusItem(item)
    }

    // MARK: - Menu

    /// The menu is rebuilt each time it opens (`menuNeedsUpdate`), so every title, state and
    /// health line is current.
    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        populate(menu)
        return menu
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector?, key: String = "", on: Bool? = nil) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        entry.isEnabled = action != nil
        if !key.isEmpty { entry.keyEquivalentModifierMask = [.command, .option] }
        if let on { entry.state = on ? .on : .off }
        menu.addItem(entry)
        return entry
    }

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let release = app?.updates.available {
            add(menu, UpdateCheckResult.menuTitle(release), #selector(openUpdate))
            menu.addItem(.separator())
        }
        // The keys are shown only while the shortcuts are registered.
        let keys = AppSettings.keyboardShortcuts
        add(menu, app?.panelVisible == true ? "Hide panel" : "Show panel", #selector(togglePanel), key: keys ? "a" : "")
        add(menu, "Jump to next waiting session", #selector(jumpToNext), key: keys ? "n" : "")
        add(menu, "Compact view", #selector(toggleCompact), on: AppSettings.compactView)
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Sources"))
        for source in Source.allCases {
            let enabled = model.enabledSources.contains(source)
            let entry = add(menu, Theme.sourceName(source), #selector(clickSource(_:)), on: enabled)
            entry.representedObject = source.rawValue
            entry.subtitle = SourceHealth.subtitle(
                source: source, enabled: enabled, hooksCurrent: enabled ? app?.hooksCurrent(source) ?? true : true,
                lastEventAt: model.lastEventAt[source], cloudProblem: model.cloudProblem,
                followingCodexLogs: model.store.sessions.contains { $0.codexWriter == true })
        }
        add(menu, "Show usage limits", #selector(toggleUsageLimits), on: model.showUsageLimits)
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Permissions"))
        if Permissions.accessibilityAllowed {
            add(menu, "Accessibility: allowed", nil)
        } else {
            add(menu, "Accessibility: not allowed — Open Settings…", #selector(openAccessibilitySettings))
        }
        switch Permissions.microphone {
        case .authorized: add(menu, "Microphone: allowed", nil)
        case .notDetermined: add(menu, "Microphone: asked when you first dictate", nil)
        default: add(menu, "Microphone: not allowed — Open Settings…", #selector(openMicrophoneSettings))
        }
        menu.addItem(.separator())

        add(menu, "Launch at login", #selector(toggleLaunchAtLogin), on: app?.launchesAtLogin == true)
        add(menu, "Keyboard shortcuts", #selector(toggleShortcuts), on: keys)
        add(menu, "Check for updates automatically", #selector(toggleAutomaticUpdates), on: AppSettings.checkForUpdates)
        menu.addItem(.separator())

        add(menu, "About Agent Glance", #selector(about))
        add(menu, "Check for Updates…", #selector(checkForUpdates))
        add(menu, "Copy Debug Info", #selector(copyDebugInfo))
        add(menu, "Report an Issue…", #selector(reportIssue))
        menu.addItem(.separator())

        add(menu, "Uninstall Agent Glance…", #selector(uninstall))
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func openUpdate() {
        if let release = app?.updates.available { NSWorkspace.shared.open(release.page) }
    }
    @objc private func togglePanel() { app?.togglePanel() }
    @objc private func jumpToNext() { app?.jumpToNextWaiting() }
    @objc private func toggleCompact() { app?.setCompact(!AppSettings.compactView) }
    @objc private func toggleLaunchAtLogin() { app?.toggleLaunchAtLogin() }
    @objc private func toggleShortcuts() { app?.setKeyboardShortcuts(!AppSettings.keyboardShortcuts) }
    @objc private func toggleUsageLimits() { model.setUsageLimits(!model.showUsageLimits) }
    @objc private func toggleAutomaticUpdates() {
        AppSettings.checkForUpdates.toggle()
        app?.updates.scheduleAutomatic()
    }
    @objc private func openAccessibilitySettings() { NSWorkspace.shared.open(Permissions.accessibilitySettings) }
    @objc private func openMicrophoneSettings() { NSWorkspace.shared.open(Permissions.microphoneSettings) }
    @objc private func about() { app?.showAbout() }
    @objc private func copyDebugInfo() { app?.copyDebugInfo() }
    @objc private func reportIssue() { app?.reportIssue() }
    @objc private func uninstall() { app?.uninstall() }
    @objc private func checkForUpdates() {
        guard let app else { return }
        Task {
            let result = await app.updates.check()
            app.announce(result.notice)
            render()
        }
    }

    /// A source that is on but whose hooks aren't what this version installs is repaired;
    /// otherwise the click turns the source on or off.
    @objc private func clickSource(_ sender: NSMenuItem) {
        guard let app, let raw = sender.representedObject as? String, let source = Source(rawValue: raw) else { return }
        let enabled = model.enabledSources.contains(source)
        if enabled, app.hooksCurrent(source) == false {
            app.setSource(source, enabled: true)
            if app.hooksCurrent(source) == true { app.announce("Repaired the \(Theme.sourceName(source)) hooks.") }
            return
        }
        app.setSource(source, enabled: !enabled)
    }
}

extension StatusItemController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        populate(menu)
    }
}
