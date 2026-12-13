import Foundation

public enum SessionState: String, Sendable, Equatable, Codable {
    case working, permission, question, done

    /// Red and yellow rows: the session is blocked on the user.
    public var needsUser: Bool { self == .permission || self == .question }
}

/// Why a turn stopped without finishing: no work is happening, though the row isn't done.
public enum Halt: String, Sendable, Equatable, Codable {
    /// The plan's usage limit ran out mid-turn.
    case usageLimit
    /// The turn ended on an error.
    case error
}

public struct SessionKey: Hashable, Sendable, Codable {
    public let source: Source
    public let id: String
    public init(source: Source, id: String) {
        self.source = source
        self.id = id
    }
}

public struct Session: Identifiable, Sendable, Equatable, Codable {
    public var key: SessionKey
    public var title: String
    public var state: SessionState
    public var status: String
    public var updatedAt: Date
    public var transcriptPath: String?
    /// Codex's async question tool returns at once and the turn ends while the card still
    /// waits; this keeps the row yellow until the next prompt.
    public var awaitingAnswer = false
    /// Working folder, used for a stand-in title until the app's own title is known.
    public var cwd: String?
    /// The first prompt the hooks saw, used for a stand-in title.
    public var firstPrompt: String?
    /// True once the title came from the agent app itself (its session record or index), so
    /// lookups can stop retrying. Stand-in titles keep this false.
    public var titleIsFinal = false
    /// Cloud sessions: when the server last saw activity.
    public var cloudActivity: Date?
    /// True while the row is yellow because the Claude app says the finished turn waits on
    /// you (a closing question, or a summary saying it's blocked), not because of a hook.
    public var waitingPerApp: Bool?
    /// True while the row shows as working only because background tasks the session started
    /// (background commands, async subagents) are still running after its turn ended.
    public var inBackground: Bool?
    /// Subagents the session is waiting on in the foreground (`Agent` tool calls between their
    /// PreToolUse and PostToolUse hooks).
    public var foregroundAgents: Int?
    /// Async subagents and background commands still running, from the transcript.
    public var backgroundAgents: Int?
    public var backgroundCommands: Int?
    /// The full text behind a red or yellow status (the whole command, the question and its
    /// choices), shown when the row is hovered.
    public var detail: String?
    /// Set when the last turn stopped on a usage limit or an error, until the next event.
    public var halt: Halt?

    /// Subagents running now, foreground and async.
    public var runningAgents: Int { (foregroundAgents ?? 0) + (backgroundAgents ?? 0) }

    public var id: SessionKey { key }

    public init(key: SessionKey, title: String, state: SessionState, status: String, updatedAt: Date,
                transcriptPath: String? = nil, awaitingAnswer: Bool = false, cwd: String? = nil,
                firstPrompt: String? = nil, titleIsFinal: Bool = false, cloudActivity: Date? = nil) {
        self.key = key
        self.title = title
        self.state = state
        self.status = status
        self.updatedAt = updatedAt
        self.transcriptPath = transcriptPath
        self.awaitingAnswer = awaitingAnswer
        self.cwd = cwd
        self.firstPrompt = firstPrompt
        self.titleIsFinal = titleIsFinal
        self.cloudActivity = cloudActivity
    }
}
