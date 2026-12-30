import Foundation

/// Links that open one exact session in its desktop app (both confirmed by hand, see "Hooks and deep links" in docs/reverse-engineering-notes.md).
public enum DeepLinks {
    public static func bundleId(_ source: Source) -> String {
        switch source {
        case .claude, .cloud: "com.anthropic.claudefordesktop"
        case .codex, .codexCloud: "com.openai.codex"
        }
    }

    /// `codex://threads/<id>`, `claude://claude.ai/epitaxy/<local id>` once the desktop id is
    /// known, or `claude://claude.ai/epitaxy/<cse_ id>` for a cloud session (the Claude app's
    /// router accepts `local_`, `session_` and `cse_` ids there).
    public static func url(for session: Session, claudeLocalId: String?) -> URL? {
        switch session.key.source {
        case .codex: URL(string: "codex://threads/\(session.key.id)")
        case .codexCloud: URL(string: "codex://threads/\(session.key.id)?hostId=\(CodexCloud.hostId)")
        case .claude: claudeLocalId.flatMap { URL(string: "claude://claude.ai/epitaxy/\($0)") }
        case .cloud: URL(string: "claude://claude.ai/epitaxy/\(session.key.id)")
        }
    }

    /// A terminal-only session may have no desktop record. Only a canonical UUID is
    /// allowed into a command the user might paste into a shell.
    public static func resumeCommand(for key: SessionKey) -> String? {
        guard let uuid = UUID(uuidString: key.id), uuid.uuidString.lowercased() == key.id.lowercased() else { return nil }
        switch key.source {
        case .claude: return "claude --resume \(key.id)"
        case .codex: return "codex resume \(key.id)"
        case .cloud, .codexCloud: return nil
        }
    }

    /// Where a cloud session is on the web, used when its app isn't installed: the session's
    /// own page on claude.ai, or Codex Cloud's list.
    public static func webURL(for key: SessionKey) -> URL? {
        switch key.source {
        case .cloud: URL(string: "https://claude.ai/code/\(key.id)")
        case .codexCloud: URL(string: "https://chatgpt.com/codex/cloud")
        case .claude, .codex: nil
        }
    }
}

/// Maps a Claude Code CLI session id (the hook's `session_id`) to the Claude desktop app's
/// `local_<uuid>` id, using the app's per-session records.
public enum ClaudeSessionIndex {
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
    }

    /// Scans `<root>/<account>/<org>/local_*.json` for the record whose `cliSessionId` matches.
    /// Each file is only parsed when its bytes contain the id, so a scan stays cheap.
    public static func localId(cliSessionId: String, root: URL = defaultRoot) -> String? {
        guard let (url, obj) = record(cliSessionId: cliSessionId, root: root) else { return nil }
        return obj["sessionId"] as? String ?? url.deletingPathExtension().lastPathComponent
    }

    /// What the Claude app's record says about a session, beyond what hooks report.
    public struct AppState: Sendable, Equatable {
        public var title: String?
        /// A turn is running.
        public var turnOpen: Bool
        public var archived: Bool
        /// Non-nil when the app shows the session as waiting on you: the turn ended on a
        /// question (`standingAsk`, or the closing question it draws answer buttons for,
        /// `answerBox`) or its summary says it is blocked on you. The text is what it needs
        /// ("" when the app gave none).
        public var waitingFor: String?

        public init(title: String?, turnOpen: Bool, waitingFor: String?, archived: Bool = false) {
            self.title = title
            self.turnOpen = turnOpen
            self.archived = archived
            self.waitingFor = waitingFor
        }
    }

    /// How long the Claude app keeps a standing question (`vm` in its code: 7 days).
    static let standingAskLifetime: TimeInterval = 7 * 24 * 3600

    public static func appState(cliSessionId: String, root: URL = defaultRoot, now: Date = Date()) -> AppState? {
        guard let obj = record(cliSessionId: cliSessionId, root: root)?.1 else { return nil }
        return appState(record: obj, now: now)
    }

    /// Mirrors the Claude app's own "needs input" rule for a finished turn.
    public static func appState(record obj: [String: Any], now: Date = Date()) -> AppState {
        let title = (obj["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let turnOpen = obj["turnOpenAt"] is NSNumber
        var waiting: String?
        let archived = obj["isArchived"] as? Bool == true
        if !archived {
            let summary = obj["postTurnSummary"] as? [String: Any]
            let summaryIsCurrent = (obj["postTurnSummaryFor"] as? String).map { $0 == obj["lastAssistantUuid"] as? String } ?? true
            let blocked = summaryIsCurrent && summary?["status_category"] as? String == "blocked"
            let ask = obj["standingAsk"] as? [String: Any]
            let askAt = (ask?["at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            let askStands = askAt.map { abs(now.timeIntervalSince($0)) < standingAskLifetime } ?? false
            // The closing question of the last reply, with buttons to answer it. It belongs to
            // that reply (`afterUuid`); once you answer, a newer reply makes it stale.
            let box = obj["answerBox"] as? [String: Any]
            let boxAsk = (box?["ask"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            let boxIsCurrent = (box?["afterUuid"] as? String).map { after in
                (obj["lastAssistantUuid"] as? String).map { $0 == after } ?? true
            } ?? false
            let boxAsks = boxAsk != nil && boxIsCurrent
            if blocked || askStands || boxAsks {
                let text = (blocked ? summary?["needs_action"] as? String : nil) ?? (askStands ? ask?["text"] as? String : nil)
                    ?? (boxAsks ? boxAsk : nil) ?? ""
                waiting = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return AppState(title: title, turnOpen: turnOpen, waitingFor: waiting, archived: archived)
    }

    /// A small thread-safe memo (lookups run on background tasks).
    private final class Memo<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Value] = [:]
        subscript(key: String) -> Value? {
            get { lock.withLock { values[key] } }
            set { lock.withLock { values[key] = newValue } }
        }
        func removeAll() { lock.withLock { values = [:] } }
        /// Adds the keys not seen yet; true when there were any.
        func insertNew(_ keys: [String], value: Value) -> Bool {
            lock.withLock {
                var added = false
                for k in keys where values[k] == nil { values[k] = value; added = true }
                return added
            }
        }
    }
    /// Which record file holds which CLI session id, so repeated lookups read one file.
    private static let recordFiles = Memo<URL>()
    /// Claude app session id → the CLI session id it runs (never changes).
    private static let hostToCli = Memo<String>()
    /// Sessions with no record (terminal sessions have none) and when that was last checked:
    /// a full scan reads every record (tens of MB), so it is repeated only after `missRetry`
    /// or once a new record file appears.
    private static let misses = Memo<Date>()
    private static let recordNames = Memo<Bool>()
    static let missRetry: TimeInterval = 30

    /// Tells the index which record files just changed (file names). Returns true when one is
    /// new, which makes sessions without a record worth looking up again.
    @discardableResult
    public static func recordFilesChanged(_ names: [String]) -> Bool {
        let records = names.filter { $0.hasPrefix("local_") && $0.hasSuffix(".json") }
        guard recordNames.insertNew(records, value: true) else { return false }
        misses.removeAll()
        return true
    }

    /// The record's contents, if `url` is the record of `cliSessionId`. Only parsed when its
    /// bytes contain the id, so scanning many records stays cheap.
    private static func parse(_ url: URL, cliSessionId: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.range(of: Data(cliSessionId.utf8)) != nil,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["cliSessionId"] as? String == cliSessionId else { return nil }
        return obj
    }

    /// The CLI session id a Claude app session (`local_<uuid>`) runs, read from its record
    /// file (`<root>/<org>/<account>/<id>.json`) and remembered.
    public static func cliSessionId(hostSessionId: String, root: URL = defaultRoot) -> String? {
        let cacheKey = root.path + "|" + hostSessionId
        if let known = hostToCli[cacheKey] { return known }
        let fm = FileManager.default
        let children = { (u: URL) in (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? [] }
        for org in children(root) {
            for account in children(org) {
                guard let data = try? Data(contentsOf: account.appendingPathComponent(hostSessionId + ".json"), options: .mappedIfSafe),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let cli = obj["cliSessionId"] as? String, !cli.isEmpty else { continue }
                hostToCli[cacheKey] = cli
                return cli
            }
        }
        return nil
    }

    /// The record file already found for this session, if any (no disk access).
    public static func knownRecordPath(cliSessionId: String, root: URL = defaultRoot) -> String? {
        recordFiles[root.path + "|" + cliSessionId]?.standardizedFileURL.path
    }

    private static func record(cliSessionId: String, root: URL) -> (URL, [String: Any])? {
        let cacheKey = root.path + "|" + cliSessionId
        if let url = recordFiles[cacheKey] {
            if let obj = parse(url, cliSessionId: cliSessionId) { return (url, obj) }
            recordFiles[cacheKey] = nil
        }
        if let missed = misses[cacheKey], Date().timeIntervalSince(missed) < missRetry { return nil }
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        var names: [String] = []
        defer { _ = recordNames.insertNew(names, value: true) }
        for case let url as URL in walker
        where url.lastPathComponent.hasPrefix("local_") && url.pathExtension == "json" {
            names.append(url.lastPathComponent)
            guard let obj = parse(url, cliSessionId: cliSessionId) else { continue }
            recordFiles[cacheKey] = url
            misses[cacheKey] = nil
            return (url, obj)
        }
        misses[cacheKey] = Date()
        return nil
    }

    /// True when this session's record has the newest `lastFocusedAt` of all records, which is
    /// how the Claude app marks the session its window is showing.
    public static func isMostRecentlyFocused(localId: String, root: URL = defaultRoot) -> Bool {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return false }
        var newest: (id: String, at: Double)?
        for case let url as URL in walker
        where url.lastPathComponent.hasPrefix("local_") && url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let at = (obj["lastFocusedAt"] as? NSNumber)?.doubleValue else { continue }
            let id = obj["sessionId"] as? String ?? url.deletingPathExtension().lastPathComponent
            if newest == nil || at > newest!.at { newest = (id, at) }
        }
        return newest?.id == localId
    }
}
