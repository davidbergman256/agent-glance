import Foundation

/// Links that open one exact session in its desktop app (both confirmed by hand, see docs/spike-findings.md).
public enum DeepLinks {
    public static func bundleId(_ source: Source) -> String {
        switch source {
        case .claude, .cloud: "com.anthropic.claudefordesktop"
        case .codex: "com.openai.codex"
        }
    }

    /// `codex://threads/<id>`, `claude://claude.ai/epitaxy/<local id>` once the desktop id is
    /// known, or `claude://claude.ai/epitaxy/<cse_ id>` for a cloud session (the Claude app's
    /// router accepts `local_`, `session_` and `cse_` ids there).
    public static func url(for session: Session, claudeLocalId: String?) -> URL? {
        switch session.key.source {
        case .codex: URL(string: "codex://threads/\(session.key.id)")
        case .claude: claudeLocalId.flatMap { URL(string: "claude://claude.ai/epitaxy/\($0)") }
        case .cloud: URL(string: "claude://claude.ai/epitaxy/\(session.key.id)")
        }
    }

    /// The claude.ai page for a cloud session, used when the Claude app isn't installed.
    public static func webURL(cloudId: String) -> URL? {
        URL(string: "https://claude.ai/code/\(cloudId)")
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

    /// The title the Claude app shows for this session (its auto title or the user's rename).
    /// The desktop app keeps it in the session record, not in the transcript.
    public static func title(cliSessionId: String, root: URL = defaultRoot) -> String? {
        guard let title = record(cliSessionId: cliSessionId, root: root)?.1["title"] as? String,
              !title.isEmpty else { return nil }
        return title
    }

    /// Which record file holds which CLI session id, so repeated lookups read one file.
    private final class RecordCache: @unchecked Sendable {
        let lock = NSLock()
        var urls: [String: URL] = [:]
        func get(_ k: String) -> URL? { lock.withLock { urls[k] } }
        func set(_ k: String, _ v: URL?) { lock.withLock { urls[k] = v } }
    }
    private static let cache = RecordCache()

    private static func parse(_ url: URL, cliSessionId: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.range(of: Data(cliSessionId.utf8)) != nil,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["cliSessionId"] as? String == cliSessionId else { return nil }
        return obj
    }

    private static func record(cliSessionId: String, root: URL) -> (URL, [String: Any])? {
        let cacheKey = root.path + "|" + cliSessionId
        if let url = cache.get(cacheKey) {
            if let obj = parse(url, cliSessionId: cliSessionId) { return (url, obj) }
            cache.set(cacheKey, nil)
        }
        let needle = Data(cliSessionId.utf8)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in walker
        where url.lastPathComponent.hasPrefix("local_") && url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.range(of: needle) != nil,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["cliSessionId"] as? String == cliSessionId else { continue }
            cache.set(cacheKey, url)
            return (url, obj)
        }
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
