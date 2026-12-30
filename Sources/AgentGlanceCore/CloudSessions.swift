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
    /// Subagents running in it (Workflow agents and background agents), from its events; nil
    /// when not looked up.
    public var agents: Int?
    public var halt: Halt?
    public var detail: String?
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
        let line = (row["status_line"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let state: SessionState = switch (bucket, worker) {
        case (_, "requires_action"): .permission
        case ("working", _), (_, "running"): .working
        case ("blocked", _): .question
        default: .done
        }
        // Active work and requests for permission take priority over an old status line.
        let halt: Halt?
        if state == .done || state == .question {
            if let line, isLimitNotice(line) {
                halt = .usageLimit
            } else if bucket == "failed" || bucket == "error" || worker == "failed" || worker == "error" {
                halt = .error
            } else {
                halt = nil
            }
        } else {
            halt = nil
        }
        let fallback: String = switch state {
        case .working: "Working"
        case .permission: "Needs permission"
        case .question: "Waiting for you"
        case .done: "Done"
        case .ended: "Ended"
        }
        let status = halt?.status ?? line.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        let title = (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Cloud session"
        let stamp = (row["last_event_at"] as? String) ?? (row["updated_at"] as? String) ?? (row["created_at"] as? String)
        return CloudSession(id: id, title: title, state: halt == nil ? state : .done, status: status,
                            lastEventAt: stamp.flatMap(ISODate.parse) ?? .distantPast,
                            archived: row["status"] as? String == "archived", halt: halt, detail: halt == nil ? nil : line)
    }

    /// A cloud status may be ordinary prose about limits. Only accept provider notices.
    static func isLimitNotice(_ line: String) -> Bool {
        let text = line.lowercased().replacingOccurrences(of: "’", with: "'")
        return (text.hasPrefix("you've hit your ") && TranscriptSignals.isUsageLimit(text))
            || text.hasPrefix("usage limit reached") || text.hasPrefix("rate limit reached")
    }
}

/// The subagents running in a cloud session, read from its newest events
/// (`GET /v1/code/sessions/<id>/events`, newest first, system messages only). Each event is
/// `{created_at, payload}` and `payload` is the session's own message:
/// - `task_progress` with `workflow_progress`: a full snapshot of a Workflow run (`task_id`),
///   one `workflow_agent` entry per agent, `state` `start` or `progress` while it runs and
///   `done` after;
/// - `task_started` (`task_type` `local_agent`, `is_backgrounded`): a background subagent;
/// - `task_notification`, or `task_updated` with a final `patch.status`: the task ended.
public enum CloudTasks {
    /// Every message type but `system`, as the Claude app names them, so the page holds only
    /// the task events.
    static let otherTypes = ["user", "assistant", "stream_event", "tool_progress", "tool_use_summary",
                             "control_request", "control_response", "keep_alive", "thinking_trace",
                             "compaction", "transcript", "env_manager_log"]
    public static let pageSize = 100

    public static func eventsURL(sessionId: String) -> URL? {
        // Session ids are letters, digits, `_` and `-`; anything else is refused, not encoded.
        guard !sessionId.isEmpty, sessionId.unicodeScalars.allSatisfy({
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-"
        }) else { return nil }
        let id = sessionId
        let excluded = otherTypes.map { "&exclude_types=\($0)" }.joined()
        return URL(string: "https://api.anthropic.com/v1/code/sessions/\(id)/events?limit=\(pageSize)&sort_order=desc" + excluded)
    }

    static let runningStates: Set<String> = ["start", "progress"]
    static let liveTaskStatuses: Set<String> = ["running", "pending"]

    /// Subagents running, from one page of events, newest first. Nil when the page isn't
    /// recognized. Only what the page shows counts: a task that started before it is missed.
    public static func runningAgents(eventsPage data: Data) -> Int? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let events = root["data"] as? [[String: Any]] else { return nil }
        var ended: Set<String> = []
        var seen: Set<String> = []
        var agents = 0
        for event in events {
            guard let m = event["payload"] as? [String: Any], m["type"] as? String == "system",
                  let task = m["task_id"] as? String else { continue }
            switch m["subtype"] as? String {
            case "task_notification":
                ended.insert(task)
            case "task_updated":
                if let status = (m["patch"] as? [String: Any])?["status"] as? String, !liveTaskStatuses.contains(status) {
                    ended.insert(task)
                }
            case "task_progress":
                guard let list = m["workflow_progress"] as? [[String: Any]],
                      !ended.contains(task), seen.insert(task).inserted else { continue }
                // At least one while the run itself goes on (between stages).
                agents += max(1, list.filter { entry in
                    entry["type"] as? String == "workflow_agent"
                        && runningStates.contains(entry["state"] as? String ?? "")
                        && (entry["error"] == nil || entry["error"] is NSNull)
                }.count)
            case "task_started":
                let type = m["task_type"] as? String
                let counts = type == "local_workflow" || (type == "local_agent" && m["is_backgrounded"] as? Bool == true)
                guard counts, !ended.contains(task), seen.insert(task).inserted else { continue }
                agents += 1
            default:
                continue
            }
        }
        return agents
    }
}

/// When to ask for the cloud session list again: every `busyInterval` while a cloud session is
/// working or waiting, every 10 s otherwise (most of the time nothing runs in the cloud, so there is no
/// reason to ask Anthropic's servers more often). Failures back off up to a minute, honoring a
/// 429's Retry-After. When the endpoint answers 404 or 410 several times in a row it has most
/// likely moved or gone, so polling stops until the user turns cloud sessions off and on.
public struct CloudPollSchedule: Sendable, Equatable {
    /// Claude's list; Codex's answers slower and is asked every `codexBusyInterval`.
    public static let busyInterval: TimeInterval = 1
    public static let codexBusyInterval: TimeInterval = 3
    public static let idleInterval: TimeInterval = 10
    public static let maxBackoff: TimeInterval = 60
    /// 404/410 answers in a row before giving up.
    public static let goneLimit = 5
    public static let unavailableMessage = "Cloud sessions unavailable: the API may have changed."

    public private(set) var failures = 0
    public private(set) var goneInARow = 0
    public private(set) var retryAfter: TimeInterval?

    private let busyInterval: TimeInterval

    public init(busyInterval: TimeInterval = Self.busyInterval) { self.busyInterval = busyInterval }

    /// The endpoint looks gone: stop polling.
    public var givenUp: Bool { goneInARow >= Self.goneLimit }

    public mutating func recordSuccess() {
        failures = 0
        goneInARow = 0
        retryAfter = nil
    }

    /// `status` is the HTTP status (nil when there was no answer or no login to ask with).
    public mutating func recordFailure(status: Int?, retryAfter: TimeInterval? = nil) {
        failures += 1
        self.retryAfter = retryAfter
        goneInARow = status == 404 || status == 410 ? goneInARow + 1 : 0
    }

    public func nextDelay(busy: Bool) -> TimeInterval {
        let base = busy ? busyInterval : Self.idleInterval
        guard failures > 0 else { return base }
        let backoff = min(Self.maxBackoff, Self.idleInterval * pow(2, Double(min(failures, 6) - 1)))
        return max(backoff, retryAfter ?? 0)
    }
}
