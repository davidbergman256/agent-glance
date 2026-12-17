import Foundation
import Testing
@testable import AgentGlanceCore

struct HookInstallerTests {
    let dir: URL
    let settings: URL
    let command = "/Apps/Agent Glance.app/Contents/MacOS/agent-glance-hook --source claude"

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        settings = dir.appendingPathComponent("settings.json")
    }

    var installer: HookInstaller {
        HookInstaller(settingsURL: settings, command: command, events: HookInstaller.claudeEvents)
    }

    func read() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! [String: Any]
    }

    func entries(_ event: String) throws -> [[String: Any]] {
        ((try read())["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
    }

    func ours(_ entry: [String: Any]) -> Bool {
        (entry["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String)?.contains("agent-glance-hook") == true }
    }

    @Test func installIntoMissingFileCreatesIt() throws {
        try installer.install()
        #expect(try entries("Stop").filter(ours).count == 1)
        #expect(installer.isInstalled())
    }

    @Test func installIntoEmptyFileTreatsItAsEmptyObject() throws {
        try Data().write(to: settings)
        try installer.install()
        #expect(try entries("Stop").filter(ours).count == 1)
    }

    @Test func installPreservesUnrelatedKeysAndOtherHooks() throws {
        let user: [String: Any] = [
            "model": "opus",
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "my-linter"]]]]],
        ]
        try JSONSerialization.data(withJSONObject: user).write(to: settings)
        try installer.install()
        #expect((try read())["model"] as? String == "opus")
        let pre = try entries("PreToolUse")
        #expect(pre.count == 2)
        #expect((pre[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String == "my-linter")
        #expect(ours(pre[1]))
    }

    @Test func installIsIdempotent() throws {
        try installer.install()
        try installer.install()
        for event in HookInstaller.claudeEvents {
            #expect(try entries(event).filter(ours).count == 1)
        }
    }

    @Test func uninstallRemovesOnlyOurs() throws {
        let user: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "my-linter"]]]]]]
        try JSONSerialization.data(withJSONObject: user).write(to: settings)
        try installer.install()
        try installer.uninstall()
        #expect(try entries("PreToolUse").count == 1)
        #expect(((try read())["hooks"] as? [String: Any])?["Stop"] == nil)
        #expect(installer.isInstalled() == false)
    }

    @Test func uninstallDropsEmptyHooksKey() throws {
        try JSONSerialization.data(withJSONObject: ["model": "opus"]).write(to: settings)
        try installer.install()
        try installer.uninstall()
        #expect((try read())["hooks"] == nil)
        #expect((try read())["model"] as? String == "opus")
    }

    @Test func malformedJSONThrowsAndLeavesFileByteIdentical() throws {
        let bad = Data("{ \"model\": \"opus\", ".utf8)
        try bad.write(to: settings)
        #expect(throws: HookInstallerError.malformedSettings) { try installer.install() }
        #expect(try Data(contentsOf: settings) == bad)
    }

    @Test func installWritesBackupOnce() throws {
        try JSONSerialization.data(withJSONObject: ["model": "first"]).write(to: settings)
        try installer.install()
        let backup = dir.appendingPathComponent("settings.json.agentglance-bak")
        let original = try Data(contentsOf: backup)
        try installer.install()
        #expect(try Data(contentsOf: backup) == original)
        #expect((try JSONSerialization.jsonObject(with: original) as? [String: Any])?["model"] as? String == "first")
    }

    @Test func matcherStarOnToolEvents() throws {
        try installer.install()
        for event in ["PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest"] {
            #expect(try entries(event).first(where: ours)?["matcher"] as? String == "*")
        }
        #expect(try entries("Stop").first(where: ours)?["matcher"] == nil)
        #expect(try entries("StopFailure").filter(ours).count == 1)
        #expect(!HookInstaller.codexEvents.contains("StopFailure"))
        let hook = (try entries("Stop").first(where: ours)?["hooks"] as? [[String: Any]])?.first
        #expect(hook?["type"] as? String == "command")
        #expect(hook?["command"] as? String == command)
        #expect(hook?["timeout"] as? Int == 2)
    }

    @Test func pathsAreNotSlashEscaped() throws {
        try installer.install()
        let text = String(decoding: try Data(contentsOf: settings), as: UTF8.self)
        #expect(text.contains("/Apps/Agent Glance.app/Contents/MacOS/agent-glance-hook"))
    }

    // MARK: - Hardening (release spec D1/D2)

    func write(_ object: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: settings)
    }

    func installer(command: String, events: [String] = HookInstaller.claudeEvents) -> HookInstaller {
        HookInstaller(settingsURL: settings, command: command, events: events)
    }

    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue
    }

    func modified(_ url: URL) throws -> Date {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as! Date
    }

    func ourCommands(_ event: String) throws -> [String] {
        try entries(event).filter(ours).flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
    }

    @Test func commandQuotesThePathAndSilencesFailure() {
        let cmd = HookInstaller.command(helperPath: "/Users/a/Library/Application Support/AgentGlance/bin/agent-glance-hook", source: .codex)
        #expect(cmd == "'/Users/a/Library/Application Support/AgentGlance/bin/agent-glance-hook' --source codex 2>/dev/null || true")
        #expect(cmd.contains("agent-glance-hook"))
    }

    @Test func commandEscapesSingleQuotes() {
        let cmd = HookInstaller.command(helperPath: "/Users/o'brien/it's/agent-glance-hook", source: .claude)
        #expect(cmd == #"'/Users/o'\''brien/it'\''s/agent-glance-hook' --source claude 2>/dev/null || true"#)
    }

    @Test func commandSurvivesARealShell() throws {
        // The quoted path must reach the program as one argument, quotes and spaces intact.
        let path = dir.appendingPathComponent("it's a \"dir\" $HOME").appendingPathComponent("agent-glance-hook").path
        let cmd = HookInstaller.command(helperPath: path, source: .claude)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "printf %s " + cmd.replacingOccurrences(of: " --source claude 2>/dev/null || true", with: "")]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == path)
    }

    @Test func isCurrentAfterInstall() throws {
        #expect(installer.isCurrent() == false)
        try installer.install()
        #expect(installer.isCurrent())
        #expect(installer.isInstalled())
    }

    @Test func stalePathIsNotCurrentAndIsRewrittenInPlace() throws {
        let old = installer(command: "'/Old/Agent Glance.app/Contents/MacOS/agent-glance-hook' --source claude")
        let user: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "my-linter"]]]]]]
        try write(user)
        try old.install()
        // The user adds a hook after ours: it must stay after ours, ours must not jump to the end.
        var root = try read()
        var hooks = root["hooks"] as! [String: Any]
        var pre = hooks["PreToolUse"] as! [Any]
        pre.append(["matcher": "Edit", "hooks": [["type": "command", "command": "my-formatter"]]])
        hooks["PreToolUse"] = pre
        root["hooks"] = hooks
        try write(root)

        #expect(old.isCurrent())
        #expect(installer.isCurrent() == false)
        #expect(installer.isInstalled())  // the loose check can't see the stale path
        try installer.install()
        #expect(installer.isCurrent())
        let after = try entries("PreToolUse")
        #expect(after.count == 3)
        #expect((after[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String == "my-linter")
        #expect((after[1]["hooks"] as? [[String: Any]])?.first?["command"] as? String == command)
        #expect((after[2]["hooks"] as? [[String: Any]])?.first?["command"] as? String == "my-formatter")
        for event in HookInstaller.claudeEvents { #expect(try ourCommands(event) == [command]) }
    }

    @Test func droppedEventIsCleanedUp() throws {
        try write(["hooks": [
            "SubagentStop": [["hooks": [["type": "command", "command": "/x/agent-glance-hook --source claude", "timeout": 2]]]],
            "PreCompact": [
                ["hooks": [["type": "command", "command": "mine"]]],
                ["hooks": [["type": "command", "command": "/x/agent-glance-hook --source claude"]]],
            ],
        ]])
        #expect(installer.isCurrent() == false)
        try installer.install()
        #expect(installer.isCurrent())
        let hooks = (try read())["hooks"] as! [String: Any]
        #expect(hooks["SubagentStop"] == nil)
        #expect((hooks["PreCompact"] as? [Any])?.count == 1)
    }

    @Test func oursUnderAnUnwantedEventIsNotCurrent() throws {
        try installer.install()
        let codexOnly = installer(command: command, events: HookInstaller.codexEvents)
        // Claude's Notification entry is ours but not wanted by the Codex event list.
        #expect(codexOnly.isCurrent() == false)
        try codexOnly.install()
        #expect(codexOnly.isCurrent())
        #expect(try entries("Notification").isEmpty)
    }

    @Test func duplicateEntriesAreNotCurrentAndCollapseToOne() throws {
        try installer.install()
        var root = try read()
        var hooks = root["hooks"] as! [String: Any]
        let stop = hooks["Stop"] as! [Any]
        hooks["Stop"] = stop + stop
        root["hooks"] = hooks
        try write(root)
        #expect(installer.isCurrent() == false)
        try installer.install()
        #expect(installer.isCurrent())
        #expect(try entries("Stop").count == 1)
    }

    @Test func changedTimeoutIsNotCurrent() throws {
        try write(["hooks": ["Stop": [["hooks": [["type": "command", "command": command, "timeout": 30]]]]]])
        let stopOnly = installer(command: command, events: ["Stop"])
        #expect(stopOnly.isCurrent() == false)
        try stopOnly.install()
        #expect(stopOnly.isCurrent())
    }

    @Test func mixedEntryKeepsTheUsersHook() throws {
        try write(["hooks": ["Stop": [["hooks": [
            ["type": "command", "command": "say done"],
            ["type": "command", "command": "/old/agent-glance-hook --source claude"],
        ]]]]])
        try installer.install()
        #expect(installer.isCurrent())
        let stop = try entries("Stop")
        #expect(stop.count == 2)
        #expect((stop[0]["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String } == ["say done"])
        try installer.uninstall()
        #expect(try entries("Stop").count == 1)
    }

    @Test func installWhenCurrentDoesNotTouchTheFile() throws {
        try installer.install()
        let before = try modified(settings)
        let bytes = try Data(contentsOf: settings)
        Thread.sleep(forTimeInterval: 0.02)
        try installer.install()
        #expect(try modified(settings) == before)
        #expect(try Data(contentsOf: settings) == bytes)
    }

    @Test func noOpUninstallDoesNotTouchTheFile() throws {
        let user: [String: Any] = ["model": "opus", "hooks": ["Stop": [["hooks": [["type": "command", "command": "say done"]]]]]]
        try write(user)
        let bytes = try Data(contentsOf: settings)
        let before = try modified(settings)
        Thread.sleep(forTimeInterval: 0.02)
        try installer.uninstall()
        #expect(try modified(settings) == before)
        #expect(try Data(contentsOf: settings) == bytes)
        #expect(!FileManager.default.fileExists(atPath: settings.path + ".agentglance-bak"))
    }

    @Test func uninstallOfMissingFileCreatesNothing() throws {
        try installer.uninstall()
        #expect(!FileManager.default.fileExists(atPath: settings.path))
    }

    @Test func uninstallRemovesOursFromEveryEvent() throws {
        try write(["hooks": ["SubagentStop": [["hooks": [["type": "command", "command": "/x/agent-glance-hook"]]]]]])
        try installer.install()
        try installer.uninstall()
        #expect((try read())["hooks"] == nil)
    }

    @Test func symlinkedSettingsFileStaysASymlink() throws {
        let dotfiles = dir.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let target = dotfiles.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: ["model": "opus"]).write(to: target)
        try FileManager.default.createSymbolicLink(at: settings, withDestinationURL: target)

        try installer.install()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: settings.path) == target.path)
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: target)) as! [String: Any]
        #expect(root["model"] as? String == "opus")
        #expect(root["hooks"] != nil)
        #expect(installer.isCurrent())
        // The backup sits next to the real file and is a plain copy of it.
        let backup = dotfiles.appendingPathComponent("settings.json.agentglance-bak")
        #expect(try FileManager.default.attributesOfItem(atPath: backup.path)[.type] as? FileAttributeType == .typeRegular)
        #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: backup)) as? [String: Any])?["hooks"] == nil)

        try installer.uninstall()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: settings.path) == target.path)
        #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])?["hooks"] == nil)
    }

    @Test func backupIsARealPrivateCopyWrittenBeforeTheFirstChange() throws {
        let original = Data(#"{"model":"opus"}"#.utf8)
        try original.write(to: settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settings.path)
        try installer.install()
        let backup = dir.appendingPathComponent("settings.json.agentglance-bak")
        #expect(try Data(contentsOf: backup) == original)
        #expect(try mode(backup) == 0o600)
        // The settings file keeps the mode it had.
        #expect(try mode(settings) == 0o644)
    }

    @Test func newSettingsFileIsPrivate() throws {
        try installer.install()
        #expect(try mode(settings) == 0o600)
        #expect(!FileManager.default.fileExists(atPath: settings.path + ".agentglance-bak"))
    }

    @Test func nonObjectHooksValueIsRefusedNotOverwritten() throws {
        let bad = try JSONSerialization.data(withJSONObject: ["hooks": ["not", "an", "object"]])
        try bad.write(to: settings)
        #expect(throws: HookInstallerError.malformedSettings) { try installer.install() }
        #expect(try Data(contentsOf: settings) == bad)
        #expect(installer.isCurrent() == false)
        try installer.uninstall()  // nothing of ours in there: no error, no write
        #expect(try Data(contentsOf: settings) == bad)
    }

    @Test func nonListEventValueIsRefusedNotOverwritten() throws {
        let bad = try JSONSerialization.data(withJSONObject: ["hooks": ["Stop": "say done"]])
        try bad.write(to: settings)
        #expect(throws: HookInstallerError.malformedSettings) { try installer.install() }
        #expect(try Data(contentsOf: settings) == bad)
    }

    @Test func foreignItemsInAnEventListAreKept() throws {
        try write(["hooks": ["Stop": ["a string the user put here", 42]]])
        try installer.install()
        let stop = ((try read())["hooks"] as? [String: Any])?["Stop"] as? [Any]
        #expect(stop?.count == 3)
        #expect(stop?.first as? String == "a string the user put here")
        #expect(installer.isCurrent())
    }

    @Test func unreadableSettingsFileThrowsWithoutWriting() throws {
        let original = Data(#"{"model":"opus"}"#.utf8)
        try original.write(to: settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: settings.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path) }

        #expect(throws: (any Error).self) { try installer.install() }
        #expect(throws: (any Error).self) { try installer.uninstall() }
        #expect(throws: (any Error).self) { try installer.checkReadable() }
        #expect(!installer.isCurrent())
        #expect(!FileManager.default.fileExists(atPath: settings.path + ".agentglance-bak"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
        #expect(try Data(contentsOf: settings) == original)
    }

    @Test func missingSettingsFileIsReadableAsEmpty() throws {
        try installer.checkReadable()
        try installer.uninstall()  // nothing to remove: no error, no file
        #expect(!FileManager.default.fileExists(atPath: settings.path))
    }

    @Test func danglingSymlinkIsWrittenThroughToItsTarget() throws {
        // A dotfiles link whose target (and its folder) doesn't exist yet, given relative.
        let target = dir.appendingPathComponent("dotfiles/claude/settings.json")
        try FileManager.default.createSymbolicLink(atPath: settings.path, withDestinationPath: "dotfiles/claude/settings.json")

        try installer.install()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: settings.path) == "dotfiles/claude/settings.json")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: target)) as! [String: Any]
        #expect(root["hooks"] != nil)
        #expect(installer.isCurrent())
        // There was nothing to back up.
        #expect(!FileManager.default.fileExists(atPath: target.path + ".agentglance-bak"))
        #expect(!FileManager.default.fileExists(atPath: settings.path + ".agentglance-bak"))
    }

    @Test func symlinkChainIsFollowedToTheEnd() throws {
        let target = dir.appendingPathComponent("real.json")
        let middle = dir.appendingPathComponent("middle.json")
        try FileManager.default.createSymbolicLink(at: middle, withDestinationURL: target)
        try FileManager.default.createSymbolicLink(at: settings, withDestinationURL: middle)

        try installer.install()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: settings.path) == middle.path)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: middle.path) == target.path)
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(installer.isCurrent())
    }

    @Test func backupThatCantBeWrittenRefusesTheWrite() throws {
        let original = Data(#"{"model":"opus"}"#.utf8)
        try original.write(to: settings)
        // Something already sits at the backup path that can't be written to: a dangling link
        // into a folder that doesn't exist.
        let backup = dir.appendingPathComponent("settings.json.agentglance-bak")
        let nowhere = dir.appendingPathComponent("missing/backup")
        try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: nowhere)

        #expect(throws: (any Error).self) { try installer.install() }
        #expect(try Data(contentsOf: settings) == original)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: backup.path) == nowhere.path)
        #expect(!FileManager.default.fileExists(atPath: nowhere.path))
    }
}
