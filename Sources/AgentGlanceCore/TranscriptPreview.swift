import Foundation

/// The agent's latest words in a session, for the hover preview: the last assistant text in a
/// Claude Code transcript or a Codex rollout log.
public enum TranscriptPreview {
    public static let limit = 600

    /// Reads the end of the transcript, a little first and more only if needed (the desktop
    /// app writes large records after each turn).
    public static func lastAssistantText(path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        for bytes in [256 * 1024, TranscriptSignals.reconcileTailBytes] {
            guard let tail = TranscriptSignals.readTail(url, bytes: bytes) else { return nil }
            if let text = lastAssistantText(tail: tail) { return text }
            if tail.count < bytes { return nil }  // already read the whole file
        }
        return nil
    }

    public static func lastAssistantText(tail: Data) -> String? {
        for line in tail.split(separator: 0x0A).reversed() {
            // Cheap filter before decoding: only lines that can carry assistant text.
            guard line.range(of: Data(#""assistant""#.utf8)) != nil || line.range(of: Data(#""agent_message""#.utf8)) != nil,
                  let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            if let text = text(in: obj).map(clean), !text.isEmpty { return clip(text) }
        }
        return nil
    }

    static func text(in obj: [String: Any]) -> String? {
        // Claude Code: {"type":"assistant","message":{"content":[{"type":"text","text":…}]}}
        if obj["type"] as? String == "assistant", let message = obj["message"] as? [String: Any] {
            if let s = message["content"] as? String { return s }
            let parts = (message["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }
            let joined = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            return joined.isEmpty ? nil : joined
        }
        // Codex: response_item message from the assistant, or an agent_message event.
        guard let payload = obj["payload"] as? [String: Any] else { return nil }
        if payload["type"] as? String == "agent_message" { return payload["message"] as? String }
        if payload["type"] as? String == "message", payload["role"] as? String == "assistant" {
            let parts = payload["content"] as? [[String: Any]] ?? []
            let joined = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    /// Trims, drops blank-line runs, app directives and markdown headings' hashes.
    static func clean(_ s: String) -> String {
        var lines: [String] = []
        for raw in s.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            while line.hasPrefix("#") { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
            if isDirective(line) { continue }
            if line.isEmpty, lines.last?.isEmpty ?? true { continue }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// A line that is an instruction to the agent's own app, not words for the reader, such as
    /// Codex's `::browser-complete{title="…"}`.
    static func isDirective(_ line: some StringProtocol) -> Bool {
        line.hasPrefix("::") && line.hasSuffix("}") && line.dropFirst(2).first?.isLetter == true
    }

    static func clip(_ s: String) -> String {
        s.count > limit ? String(s.prefix(limit - 1)) + "…" : s
    }
}
