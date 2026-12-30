import Foundation

/// Where a session runs. `claude` and `codex` run on this Mac and report through hooks;
/// `cloud` (Claude Code on Anthropic's servers) and `codexCloud` (Codex on OpenAI's) are polled.
public enum Source: String, Codable, Sendable {
    case claude, codex, cloud, codexCloud

    /// What the user turns on and off. `cloud` stands for both providers' cloud sessions.
    public static let choices: [Source] = [.claude, .codex, .cloud]

    /// Sources fed by hooks installed into the agent's settings file.
    public var usesHooks: Bool { !isCloud }
    public var isCloud: Bool { self == .cloud || self == .codexCloud }
    public var isCodex: Bool { self == .codex || self == .codexCloud }
}

/// Any JSON value, used for free-form hook fields such as `tool_input`.
public enum JSONValue: Decodable, Sendable, Equatable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public var string: String? { if case .string(let s) = self { s } else { nil } }
    public subscript(key: String) -> JSONValue? { if case .object(let o) = self { o[key] } else { nil } }
    public subscript(index: Int) -> JSONValue? {
        if case .array(let a) = self, a.indices.contains(index) { a[index] } else { nil }
    }
}

/// One hook invocation, as forwarded by `agent-glance-hook`:
/// `{"source": "...", "pid": <the agent's process>, "payload": {hook JSON}}`.
public struct HookEvent: Decodable, Sendable {
    public let source: Source
    public let name: String
    public let sessionId: String
    public let transcriptPath: String?
    public let toolName: String?
    public let toolInput: [String: JSONValue]?
    public let notificationType: String?
    public let message: String?
    /// Claude StopFailure reports the error directly, sometimes before the log is flushed.
    public let failure: Halt?
    public let failureMessage: String?
    public let cwd: String?
    /// The prompt text, on `UserPromptSubmit`.
    public let prompt: String?
    /// Set when a subagent's own tool call fired the hook (its events carry the parent's
    /// session id).
    public let agentId: String?
    /// The agent process that ran the hook (absent from older hook builds).
    public let pid: Int32?
    /// When that process started, filled in by the app on arrival (to tell it from a later
    /// process that reuses the number).
    public var processStartedAt: Date?

    private enum EnvelopeKeys: String, CodingKey { case source, pid, payload }
    private enum PayloadKeys: String, CodingKey {
        case name = "hook_event_name", sessionId = "session_id", transcriptPath = "transcript_path"
        case toolName = "tool_name", toolInput = "tool_input"
        case notificationType = "notification_type", message, cwd, prompt
        case agentId = "agent_id"
        case error, errorDetails = "error_details", lastAssistantMessage = "last_assistant_message"
    }

    public init(from decoder: Decoder) throws {
        let env = try decoder.container(keyedBy: EnvelopeKeys.self)
        source = try env.decode(Source.self, forKey: .source)
        pid = (try? env.decodeIfPresent(Int32.self, forKey: .pid)).flatMap { $0.flatMap { $0 > 1 ? $0 : nil } }
        let p = try env.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        name = try p.decode(String.self, forKey: .name)
        sessionId = try p.decode(String.self, forKey: .sessionId)
        transcriptPath = try p.decodeIfPresent(String.self, forKey: .transcriptPath)
        toolName = try p.decodeIfPresent(String.self, forKey: .toolName)
        toolInput = try? p.decodeIfPresent([String: JSONValue].self, forKey: .toolInput)
        notificationType = try p.decodeIfPresent(String.self, forKey: .notificationType)
        message = try p.decodeIfPresent(String.self, forKey: .message)
        if name == "StopFailure", source == .claude {
            let code = try? p.decode(String.self, forKey: .error)
            let message = (try? p.decode(String.self, forKey: .lastAssistantMessage))
                ?? (try? p.decode(String.self, forKey: .errorDetails)) ?? code
            failureMessage = message
            failure = code == "rate_limit" || TranscriptSignals.isUsageLimit(message ?? "") ? .usageLimit : .error
        } else {
            failure = nil
            failureMessage = nil
        }
        cwd = try? p.decodeIfPresent(String.self, forKey: .cwd)
        prompt = try? p.decodeIfPresent(String.self, forKey: .prompt)
        agentId = (try? p.decodeIfPresent(String.self, forKey: .agentId)).flatMap { $0?.isEmpty == false ? $0 : nil }
    }
}
