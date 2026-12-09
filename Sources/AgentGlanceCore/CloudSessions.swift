import Foundation

/// One Claude Code session running on Anthropic's servers, as listed by
/// `GET https://api.anthropic.com/v1/code/sessions`.
public struct CloudSession: Sendable, Equatable {
    public var id: String
    public var title: String
    public var state: SessionState
    public var status: String
    public var lastEventAt: Date
    /// Archived (closed in the Claude app or on the web).
    public var archived: Bool
}

public enum CloudSessions {
    public static let listURL = URL(string: "https://api.anthropic.com/v1/code/sessions?limit=100")!

    /// Parses the list response. Remote Control ("bridge") sessions are skipped: they run on
    /// this Mac, so hooks already report them.
    public static func parse(_ data: Data) -> [CloudSession]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = root["data"] as? [[String: Any]] else { return nil }
        return rows.compactMap(session)
    }

    static func session(_ row: [String: Any]) -> CloudSession? {
        guard let id = row["id"] as? String else { return nil }
        if row["environment_kind"] as? String == "bridge" || row["bound_device_uuid"] is String { return nil }
        let bucket = row["status_bucket"] as? String
        let worker = row["worker_status"] as? String
        let state: SessionState = switch (bucket, worker) {
        case (_, "requires_action"): .permission
        case ("working", _), (_, "running"): .working
        case ("blocked", _): .question
        default: .done
        }
        let line = (row["status_line"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let fallback: String = switch state {
        case .working: "Working"
        case .permission: "Needs permission"
        case .question: "Waiting for you"
        case .done: "Done"
        }
        let status = line ?? fallback
        let title = (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Cloud session"
        let stamp = (row["last_event_at"] as? String) ?? (row["updated_at"] as? String) ?? (row["created_at"] as? String)
        return CloudSession(id: id, title: title, state: state, status: status,
                            lastEventAt: stamp.flatMap(date) ?? .distantPast,
                            archived: row["status"] as? String == "archived")
    }

    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
