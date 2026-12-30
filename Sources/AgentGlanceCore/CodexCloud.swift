import Foundation

/// Codex tasks running on OpenAI's servers, listed the way the ChatGPT app does it: a JSON call
/// to its cloud backend, `{"method": "/…ThreadService/ListThreads", "request": {…}}`. Only
/// threads started as Codex Cloud tasks are asked for (`originators`); the same service also
/// holds ordinary ChatGPT conversations, which never belong in the list.
public enum CodexCloud {
    public static let url = URL(string: "https://codex-cloud-backend.chatgpt.com/grpc")!
    public static let originator = "codex_cloud"
    /// The ChatGPT app's name for its cloud host, needed in a link to a cloud thread.
    public static let hostId = "durable"
    static let pageSize = 50

    public static var requestBody: Data {
        let request: [String: Any] = [
            "limit": pageSize, "archived": false,
            "sortKey": "THREAD_SORT_KEY_UPDATED_AT", "sortDirection": "SORT_DIRECTION_DESC",
            "originators": ["values": [originator]],
        ]
        let call: [String: Any] = ["method": "/oaiproto.codex_app_server_backend.ThreadService/ListThreads", "request": request]
        return (try? JSONSerialization.data(withJSONObject: call, options: .sortedKeys)) ?? Data()
    }

    /// Nil when the answer isn't recognized. Empty lists are left out of the JSON, so
    /// `{"data": {}}` means there are no tasks.
    public static func parse(_ data: Data) -> [CloudSession]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["data"] as? [String: Any] else { return nil }
        guard let rows = list["values"] else { return [] }
        return (rows as? [[String: Any]])?.compactMap(session)
    }

    static func session(_ row: [String: Any]) -> CloudSession? {
        // A subagent's own thread belongs to its parent's row.
        guard let id = row["id"] as? String, !id.isEmpty, row["originator"] as? String == originator,
              (row["parentThreadId"] as? String ?? "").isEmpty else { return nil }
        let (state, status, halt) = state(row["status"] as? [String: Any] ?? [:])
        let title = [row["name"], row["preview"]].lazy.compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        return CloudSession(id: id, title: title ?? "Codex Cloud task", state: state, status: status,
                            lastEventAt: seconds(row["updatedAt"]) ?? seconds(row["createdAt"]) ?? .distantPast,
                            archived: false, halt: halt)
    }

    /// `status` holds one key: `active` (with what it waits on, if anything), `idle`,
    /// `notLoaded` (idle and unloaded) or `systemError`.
    private static func state(_ status: [String: Any]) -> (SessionState, String, Halt?) {
        if let active = status["active"] as? [String: Any] {
            let flags = (active["activeFlags"] as? [String: Any])?["values"] as? [String] ?? []
            if flags.contains("THREAD_ACTIVE_FLAG_WAITING_ON_APPROVAL") { return (.permission, "Needs permission", nil) }
            if flags.contains("THREAD_ACTIVE_FLAG_WAITING_ON_USER_INPUT") { return (.question, "Waiting for you", nil) }
            return (.working, "Working", nil)
        }
        if status["systemError"] != nil { return (.done, Halt.error.status, .error) }
        return (.done, "Done", nil)
    }

    /// 64-bit numbers arrive as strings in this JSON.
    private static func seconds(_ value: Any?) -> Date? {
        let number = (value as? String).flatMap(TimeInterval.init) ?? (value as? NSNumber)?.doubleValue
        return number.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }
}

/// The ChatGPT login Codex keeps in `~/.codex/auth.json`, read-only: Codex renews it itself.
public enum CodexLogin {
    /// The headers that carry it, or nil when Codex isn't signed in with ChatGPT.
    public static func headers(authFile data: Data) -> [String: String]? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty else { return nil }
        var headers = ["Authorization": "Bearer \(token)"]
        if let account = tokens["account_id"] as? String { headers["ChatGPT-Account-Id"] = account }
        return headers
    }
}
