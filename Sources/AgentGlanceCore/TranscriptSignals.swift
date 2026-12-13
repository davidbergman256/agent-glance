import Foundation

/// Reads the end of a Claude Code transcript for things no hook reports, or that happened while
/// Agent Glance wasn't running. Denying a permission (or stopping a turn with Esc) writes a
/// rejected tool result and an "interrupted" marker, then the turn ends without a `Stop` hook.
public enum TranscriptSignals {
    public static let tailBytes = 16 * 1024
    /// Enough to get past the large request records the desktop app writes after each turn.
    public static let reconcileTailBytes = 2 * 1024 * 1024
    static let interruptMarker = "[Request interrupted by user"

    public enum TurnState: Equatable, Sendable {
        /// The newest entry is the assistant's final answer (`stop_reason: end_turn`).
        case ended
        /// The newest entry is the interrupt marker or a rejected tool use.
        case interrupted
        /// The turn stopped because the plan's usage limit ran out (message as shown to the user).
        case usageLimit(String)
        /// The turn stopped on another error.
        case failed(String)
        /// Still mid-turn, or nothing readable.
        case unknown
    }

    /// True when the newest user/assistant entry is the interrupt marker or a rejected tool use.
    public static func isInterrupted(tail: Data) -> Bool {
        turnState(tail: tail) == .interrupted
    }

    public static func turnState(tail: Data) -> TurnState {
        for line in tail.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "event_msg", let codex = codexTurnState(obj["payload"] as? [String: Any]) { return codex }
            guard type == "user" || type == "assistant" else { continue }
            if type == "assistant" {
                // Claude Code's own error entry: {"isApiErrorMessage":true,"error":"rate_limit",
                // "message":{"content":[{"text":"You've hit your 5-hour limit · resets 12:10pm"}]}}
                if obj["isApiErrorMessage"] as? Bool == true {
                    let parts = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                    let text = parts.compactMap { $0["text"] as? String }.joined(separator: " ")
                    if obj["error"] as? String == "rate_limit" || isUsageLimit(text) { return .usageLimit(text) }
                    return .failed(text)
                }
                let reason = (obj["message"] as? [String: Any])?["stop_reason"] as? String
                return reason == "end_turn" || reason == "stop_sequence" ? .ended : .unknown
            }
            if (obj["toolUseResult"] as? String) == "User rejected tool use" { return .interrupted }
            let content = (obj["message"] as? [String: Any])?["content"]
            if let text = content as? String { return text.hasPrefix(interruptMarker) ? .interrupted : .unknown }
            let parts = content as? [[String: Any]] ?? []
            return parts.contains { ($0["text"] as? String)?.hasPrefix(interruptMarker) == true } ? .interrupted : .unknown
        }
        return .unknown
    }

    /// Codex rollout events that settle a turn: `task_complete` (with an `error` when it
    /// failed, such as running out of usage), `turn_aborted`; a new turn's start means unsettled.
    static func codexTurnState(_ payload: [String: Any]?) -> TurnState? {
        switch payload?["type"] as? String {
        case "task_complete":
            guard let error = payload?["error"] as? [String: Any] else { return .ended }
            let message = error["message"] as? String ?? ""
            return isUsageLimit(message) ? .usageLimit(message) : .failed(message)
        case "turn_aborted":
            return .interrupted
        case "task_started", "user_message":
            return .unknown
        default:
            return nil
        }
    }

    static func isUsageLimit(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("usage limit") || t.contains("hit your limit") || t.range(of: #"hit your [0-9a-z-]+ limit"#, options: .regularExpression) != nil
    }

    /// Reads the last `bytes` of a file.
    public static func readTail(_ url: URL, bytes: Int = tailBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(bytes) ? size - UInt64(bytes) : 0)
        return try? handle.readToEnd()
    }

    /// Last modification time of a file, if it exists.
    public static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
}
