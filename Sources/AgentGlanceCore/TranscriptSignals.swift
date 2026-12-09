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
                  let type = obj["type"] as? String, type == "user" || type == "assistant" else { continue }
            if type == "assistant" {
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
