import AgentGlanceCore
import AppKit
import ServiceManagement

/// "Uninstall Agent Glance…": takes out everything the app put on the Mac, in an order that
/// leaves nothing half-done behind. The agents' hooks go first (if a settings file can't be
/// changed, nothing else is touched and the user is told which), then Launch at login, the
/// support folder (socket, saved rows, usage cache, the hook helper), the preferences, and last
/// the app itself, to the Trash. The backups of the agents' settings made before the first
/// change are left where they are.
enum Uninstaller {
    static var defaultsDomain: String { Bundle.main.bundleIdentifier ?? "com.agentglance.app" }
}

extension AppDelegate {
    func uninstall() {
        let backups = Source.allCases.compactMap(installer).map {
            $0.settingsURL.resolvingSymlinksInPath().appendingPathExtension("agentglance-bak")
        }.filter { FileManager.default.fileExists(atPath: $0.path) }
        let alert = NSAlert()
        alert.messageText = "Uninstall Agent Glance?"
        var text = """
        This removes Agent Glance's hooks from Claude Code and Codex, turns off Launch at login, \
        deletes its data and preferences, and moves the app to the Trash.
        """
        if !backups.isEmpty {
            text += "\n\nThe backups of your settings it made before its first change stay where they are:\n"
                + backups.map { Self.displayPath($0) }.joined(separator: "\n")
        }
        alert.informativeText = text
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // 1. Hooks, both agents, whether or not the source is on now.
        for source in Source.allCases {
            guard let installer = installer(source) else { continue }
            do {
                try installer.uninstall()
            } catch {
                Log.hooks.error("Uninstall: couldn't remove \(source.rawValue, privacy: .public) hooks: \(error.localizedDescription, privacy: .public)")
                let failed = NSAlert()
                failed.messageText = "Couldn't remove the \(Theme.sourceName(source)) hooks"
                failed.informativeText = """
                \(Self.displayPath(installer.settingsURL)) couldn't be read as JSON, so Agent Glance left it \
                alone and stopped uninstalling. Fix the file (or remove the entries that mention \
                agent-glance-hook), then choose Uninstall again.
                """
                failed.runModal()
                return
            }
        }
        // 2. Launch at login.
        if SMAppService.mainApp.status != .notRegistered {
            do { try SMAppService.mainApp.unregister() } catch {
                Log.app.error("Uninstall: couldn't remove the login item: \(error.localizedDescription, privacy: .public)")
            }
        }
        // 3. Stop everything that writes, then delete the support folder and preferences.
        shutDownForUninstall()
        do { try FileManager.default.removeItem(at: Paths.supportDir) } catch {
            Log.app.error("Uninstall: couldn't delete the support folder: \(error.localizedDescription, privacy: .public)")
        }
        UserDefaults.standard.removePersistentDomain(forName: Uninstaller.defaultsDomain)
        // 4. The app itself (not a `swift run` build's folder), then quit.
        guard isAppBundle else {
            NSApp.terminate(nil)
            return
        }
        let app = Bundle.main.bundleURL
        NSWorkspace.shared.recycle([app]) { _, error in
            let failure = error?.localizedDescription
            Task { @MainActor in
                if let failure {
                    Log.app.error("Uninstall: couldn't move the app to the Trash: \(failure, privacy: .public)")
                    let manual = NSAlert()
                    manual.messageText = "Agent Glance is uninstalled"
                    manual.informativeText = "It couldn't move itself to the Trash. Drag Agent Glance to the Trash to finish: \(AppDelegate.displayPath(app))"
                    NSApp.activate()
                    manual.runModal()
                }
                NSApp.terminate(nil)
            }
        }
    }
}
