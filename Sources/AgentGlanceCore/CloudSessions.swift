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
                            lastEventAt: stamp.flatMap(ISODate.parse) ?? .distantPast,
                            archived: row["status"] as? String == "archived")
    }
}

/// When to ask for the cloud session list again: every second while a cloud session is working
/// or waiting, every 10 s otherwise (most of the time nothing runs in the cloud, so there is no
/// reason to ask Anthropic's servers more often). Failures back off up to a minute, honoring a
/// 429's Retry-After. When the endpoint answers 404 or 410 several times in a row it has most
/// likely moved or gone, so polling stops until the user turns cloud sessions off and on.
public struct CloudPollSchedule: Sendable, Equatable {
    public static let busyInterval: TimeInterval = 1
    public static let idleInterval: TimeInterval = 10
    public static let maxBackoff: TimeInterval = 60
    /// 404/410 answers in a row before giving up.
    public static let goneLimit = 5
    public static let unavailableMessage = "Cloud sessions unavailable: the API may have changed."

    public private(set) var failures = 0
    public private(set) var goneInARow = 0
    public private(set) var retryAfter: TimeInterval?

    public init() {}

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
        let base = busy ? Self.busyInterval : Self.idleInterval
        guard failures > 0 else { return base }
        let backoff = min(Self.maxBackoff, Self.idleInterval * pow(2, Double(min(failures, 6) - 1)))
        return max(backoff, retryAfter ?? 0)
    }
}
