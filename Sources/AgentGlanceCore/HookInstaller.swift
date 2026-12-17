import Foundation

public enum HookInstallerError: Error, Equatable {
    /// The file (or its `hooks` value, or one event's list) isn't the shape we expect. We refuse
    /// rather than overwrite something we don't understand.
    case malformedSettings
}

/// Adds and removes Agent Glance's hook entries in a Claude Code `settings.json` or a Codex
/// `hooks.json`, leaving every other key and every other hook untouched. Our hooks are
/// recognised by their command containing `agent-glance-hook`.
public struct HookInstaller: Sendable {
    public let settingsURL: URL
    public let command: String
    public let events: [String]

    public static let claudeEvents = [
        "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure",
        "Notification", "Stop", "StopFailure", "SessionEnd",
    ]
    /// Codex has no `Notification` hook.
    public static let codexEvents = [
        "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop", "SessionEnd",
    ]
    static let toolEvents: Set<String> = ["PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest"]
    static let marker = "agent-glance-hook"
    static let timeoutSeconds = 2
    static let backupExtension = "agentglance-bak"

    public init(settingsURL: URL, command: String, events: [String]) {
        self.settingsURL = settingsURL
        self.command = command
        self.events = events
    }

    // MARK: - Command

    /// The one place the hook command is spelled out. The path is single-quoted (it usually
    /// contains a space, and `'` inside it is escaped the POSIX way) so the shell the agent runs
    /// it with sees one word. Errors are silenced and the exit status forced to 0 so a missing
    /// helper (app deleted without uninstalling) never shows up as a failing hook in the agent.
    /// The path is the stable copy in Application Support, so moving or updating the app never
    /// changes this string and Codex doesn't ask to trust the hooks again.
    public static func command(helperPath: String, source: Source) -> String {
        "\(shellQuoted(helperPath)) --source \(source.rawValue) 2>/dev/null || true"
    }

    static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Install / uninstall

    /// Removes our hooks from every event (so events we no longer use don't linger), then puts
    /// the current entry under each of `events`. An existing entry of ours is replaced where it
    /// sits rather than moved to the end, so the order of the user's own hooks never changes
    /// (Codex asks to re-trust hooks when the file shifts). Writes nothing when the file
    /// already says exactly this.
    public func install() throws {
        let original = try load()
        var root = original
        var hooks = try hooksDict(root)
        let wanted = Set(events)
        var placed: Set<String> = []
        for (event, value) in hooks {
            guard let list = value as? [Any] else {
                if wanted.contains(event) { throw HookInstallerError.malformedSettings }
                continue
            }
            var kept: [Any] = []
            for item in list {
                guard let entry = item as? [String: Any], Self.isOurs(entry) else { kept.append(item); continue }
                let remnant = Self.withoutOurHooks(entry)
                // A purely-ours entry is swapped in place; a mixed one keeps the user's part there.
                if remnant == nil, wanted.contains(event), !placed.contains(event) {
                    kept.append(expectedEntry(for: event))
                    placed.insert(event)
                }
                if let remnant { kept.append(remnant) }
            }
            hooks[event] = kept.isEmpty && !list.isEmpty ? nil : kept
        }
        for event in events where !placed.contains(event) {
            var list = hooks[event] as? [Any] ?? []
            list.append(expectedEntry(for: event))
            hooks[event] = list
            placed.insert(event)
        }
        root["hooks"] = hooks
        guard !NSDictionary(dictionary: root).isEqual(to: original) else { return }
        try save(root)
    }

    /// Removes every hook of ours from every event. Writes nothing (the file isn't even touched)
    /// when there was nothing of ours to remove.
    public func uninstall() throws {
        var root = try load()
        // No `hooks` object (or one we can't read) holds nothing of ours to remove.
        guard var hooks = root["hooks"] as? [String: Any] else { return }
        var removed = false
        for (event, value) in hooks {
            guard let list = value as? [Any] else { continue }
            var kept: [Any] = []
            var changed = false
            for item in list {
                guard let entry = item as? [String: Any], Self.isOurs(entry) else { kept.append(item); continue }
                changed = true
                if let remnant = Self.withoutOurHooks(entry) { kept.append(remnant) }
            }
            guard changed else { continue }
            removed = true
            hooks[event] = kept.isEmpty ? nil : kept
        }
        guard removed else { return }
        root["hooks"] = hooks.isEmpty ? nil : hooks
        try save(root)
    }

    /// Throws what `uninstall()` would throw before writing anything: the file exists but can't
    /// be read, or isn't a JSON object. Lets a caller check every file before changing any.
    public func checkReadable() throws {
        _ = try load()
    }

    /// True when the file holds exactly what `install()` would write for us: under each of
    /// `events` one entry of ours, carrying `command`, and nothing of ours under any other
    /// event. A stale path, a changed timeout or an event we dropped all make it false, and
    /// the caller reinstalls.
    public func isCurrent() -> Bool {
        guard let root = try? load(), let hooks = try? hooksDict(root) else { return false }
        let wanted = Set(events)
        for (event, value) in hooks {
            let ours = (value as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter(Self.isOurs)
            if wanted.contains(event) {
                guard ours.count == 1, NSDictionary(dictionary: ours[0]).isEqual(to: expectedEntry(for: event)) else {
                    return false
                }
            } else if !ours.isEmpty {
                return false
            }
        }
        return wanted.allSatisfy { hooks[$0] != nil }
    }

    /// Looser than `isCurrent()`: some entry of ours sits under each event, whatever its command.
    public func isInstalled() -> Bool {
        guard let root = try? load(), let hooks = root["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { event in
            (hooks[event] as? [Any] ?? []).contains { ($0 as? [String: Any]).map(Self.isOurs) ?? false }
        }
    }

    // MARK: - Entries

    func expectedEntry(for event: String) -> [String: Any] {
        var entry: [String: Any] = ["hooks": [["type": "command", "command": command, "timeout": Self.timeoutSeconds]]]
        if Self.toolEvents.contains(event) { entry["matcher"] = "*" }
        return entry
    }

    static func isOurHook(_ hook: Any) -> Bool {
        ((hook as? [String: Any])?["command"] as? String)?.contains(marker) == true
    }

    static func isOurs(_ entry: [String: Any]) -> Bool {
        (entry["hooks"] as? [Any] ?? []).contains(where: isOurHook)
    }

    /// The entry with our hooks taken out, or nil when nothing of the user's is left in it.
    static func withoutOurHooks(_ entry: [String: Any]) -> [String: Any]? {
        let rest = (entry["hooks"] as? [Any] ?? []).filter { !isOurHook($0) }
        guard !rest.isEmpty else { return nil }
        var copy = entry
        copy["hooks"] = rest
        return copy
    }

    func hooksDict(_ root: [String: Any]) throws -> [String: Any] {
        guard let value = root["hooks"] else { return [:] }
        guard let dict = value as? [String: Any] else { throw HookInstallerError.malformedSettings }
        return dict
    }

    // MARK: - File handling

    /// The file actually read and written. A settings file that is a symlink (say into a
    /// dotfiles repo) is followed, so the atomic write replaces its target, not the link. The
    /// link is followed by hand, link by link, because `resolvingSymlinksInPath()` leaves a link
    /// whose target doesn't exist yet as it is, and writing there would replace the link.
    var resolvedURL: URL {
        let fm = FileManager.default
        var url = settingsURL.standardizedFileURL
        // A chain longer than the kernel's own limit fails to read in `load()`, so nothing is written.
        for _ in 0..<32 {
            guard let destination = try? fm.destinationOfSymbolicLink(atPath: url.path) else { break }
            url = URL(fileURLWithPath: destination, relativeTo: url.deletingLastPathComponent()).standardizedFileURL
        }
        return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
    }

    /// Where the one backup is kept: next to the file actually written.
    public var backupURL: URL { resolvedURL.appendingPathExtension(Self.backupExtension) }

    /// Missing or blank files count as `{}`; anything else that isn't a JSON object is refused.
    /// A file that exists but can't be read (no permission, an I/O error) throws that error,
    /// so it is never overwritten as if it were empty.
    func load() throws -> [String: Any] {
        guard let data = try Self.readIfPresent(resolvedURL) else { return [:] }
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
        guard let obj = try? JSONSerialization.jsonObject(with: data), let dict = obj as? [String: Any] else {
            throw HookInstallerError.malformedSettings
        }
        return dict
    }

    /// The file's bytes, nil when there is no such file, or the error reading it.
    static func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }

    /// Backs the file up once, then writes atomically, keeping the file's permissions (an
    /// atomic write would otherwise reset them). A file we create is 0600: settings files can
    /// hold API keys in their `env`. If the backup can't be made, nothing is written.
    func save(_ root: [String: Any]) throws {
        let url = resolvedURL
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeBackupIfNeeded()
        let mode = (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// A real copy of the bytes (not `copyItem`, which would clone a symlink or extended
    /// attributes), made once, before our first write to the file. Private to the user. Created
    /// exclusively and never through a link; anything already in the way that isn't a readable
    /// file (a dangling link, say) is an error, not a reason to skip the backup.
    func writeBackupIfNeeded() throws {
        let path = backupURL.path
        guard !FileManager.default.fileExists(atPath: path), let data = try Self.readIfPresent(resolvedURL) else { return }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.backupError(path: path, errno: errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
    }

    private static func backupError(path: String, errno code: Int32) -> CocoaError {
        CocoaError(.fileWriteUnknown, userInfo: [
            NSFilePathErrorKey: path,
            NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO),
        ])
    }
}
