import Foundation

public enum SessionState: String, Sendable, Equatable, Codable {
    case working, permission, question, done, ended

    public var isActive: Bool { self == .working || needsUser }

    /// Red and yellow rows: the session is blocked on the user.
    public var needsUser: Bool { self == .permission || self == .question }
}

/// Why a turn stopped without finishing: no work is happening, though the row isn't done.
public enum Halt: String, Sendable, Equatable, Codable {
    /// The plan's usage limit ran out mid-turn.
    case usageLimit
    /// The turn ended on an error.
    case error

    var status: String { self == .usageLimit ? "Hit usage limit" : "Stopped by an error" }
}

public struct SessionKey: Hashable, Sendable, Codable {
    public let source: Source
    public let id: String
    public init(source: Source, id: String) {
        self.source = source
        self.id = id
    }
}

/// A question still waiting on the user, as the row shows it.
public struct Ask: Sendable, Equatable, Codable {
    public var status: String
    public var detail: String?
    public init(status: String, detail: String?) {
        self.status = status
        self.detail = detail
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
    /// While red because of a `PermissionRequest`: which tool call it is for (`SessionStore.toolKey`).
    /// Tool calls from other subagents leave the row red; this one's own events clear it.
    public var permissionFor: String?
    /// When the current turn's prompt arrived (an interrupt written before it is old news).
    public var turnStartedAt: Date?
    /// A question Codex asked without waiting (`request_user_input_async`): its card keeps
    /// waiting while the agent works on, so the row turns yellow again when the turn ends.
    public var pendingAsk: Ask?
    /// The agent's process (from the hook) and when it started, to notice it ending.
    public var pid: Int32?
    public var pidStartedAt: Date?
    /// A Codex server can close just this thread while its process stays alive.
    public var codexWriter: Bool?

    /// Subagents running now, foreground and async.
    public var runningAgents: Int { (foregroundAgents ?? 0) + (backgroundAgents ?? 0) }
    /// Async subagents and background commands still running.
    public var backgroundWork: Int { (backgroundAgents ?? 0) + (backgroundCommands ?? 0) }
    /// The last turn stopped on a usage limit or an error and nothing has happened since.
    public var isHalted: Bool { halt != nil && state == .done }

    /// The row stops working: done, with nothing left pending. The one way every path (a
    /// finished turn, Esc, a denied permission, a used-up limit, the process ending) ends a
    /// row, so none of them can leave a stale flag behind.
    public mutating func finish(_ status: String, halt: Halt? = nil, detail: String? = nil, at now: Date) {
        state = .done
        self.status = status
        self.halt = halt
        self.detail = detail
        awaitingAnswer = false
        waitingPerApp = nil
        inBackground = nil
        foregroundAgents = nil
        permissionFor = nil
        pendingAsk = nil
        updatedAt = now
    }

    /// A session exit is distinct from the end of a turn. Forget the host so reopening
    /// can never activate a terminal that now belongs to a different session.
    mutating func endProcess(at now: Date) {
        guard key.source.usesHooks, state != .ended else { return }
        finish("Ended", at: now)
        state = .ended
        pid = nil
        pidStartedAt = nil
        codexWriter = nil
        backgroundAgents = nil
        backgroundCommands = nil
        turnStartedAt = nil
    }

    /// A detached scan belongs only to the turn and host it started reading.
    func sameTurn(as other: Session) -> Bool {
        key == other.key && pid == other.pid && pidStartedAt == other.pidStartedAt
            && turnStartedAt == other.turnStartedAt && transcriptPath == other.transcriptPath
    }

    /// Both the maintenance sweep and click handling must agree about PID reuse.
    public func processStatus(startTime: (Int32) -> Date? = SessionProcesses.startTime) -> FocusRoute.Process {
        if state == .ended { return .ended }
        guard let pid, pid > 1 else { return .unknown }
        guard let current = startTime(pid) else { return .ended }
        guard let pidStartedAt else { return .unknown }
        return abs(current.timeIntervalSince(pidStartedAt)) < 0.001 ? .running : .ended
    }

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

extension Session {
    /// Lenient: every field but the key may be missing or unknown (a row saved by an older or
    /// newer build), so one odd field never costs the row.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ key: CodingKeys) -> T? { (try? c.decodeIfPresent(T.self, forKey: key)) ?? nil }
        self.init(key: try c.decode(SessionKey.self, forKey: .key),
                  title: get(.title) ?? "Session",
                  state: (get(.state) as String?).flatMap(SessionState.init(rawValue:)) ?? .done,
                  status: get(.status) ?? "",
                  updatedAt: get(.updatedAt) ?? Date(),
                  transcriptPath: get(.transcriptPath),
                  awaitingAnswer: get(.awaitingAnswer) ?? false,
                  cwd: get(.cwd),
                  firstPrompt: get(.firstPrompt),
                  titleIsFinal: get(.titleIsFinal) ?? false,
                  cloudActivity: get(.cloudActivity))
        waitingPerApp = get(.waitingPerApp)
        inBackground = get(.inBackground)
        foregroundAgents = get(.foregroundAgents)
        backgroundAgents = get(.backgroundAgents)
        backgroundCommands = get(.backgroundCommands)
        detail = get(.detail)
        halt = (get(.halt) as String?).flatMap(Halt.init(rawValue:))
        permissionFor = get(.permissionFor)
        turnStartedAt = get(.turnStartedAt)
        pendingAsk = get(.pendingAsk)
        pid = get(.pid)
        pidStartedAt = get(.pidStartedAt)
        codexWriter = get(.codexWriter)
        // Older versions persisted a closed process as a green "done" row.
        if state == .done, status == "Ended" { endProcess(at: updatedAt) }
        if key.source == .cloud, state == .done || state == .question, CloudSessions.isLimitNotice(status) {
            finish(Halt.usageLimit.status, halt: .usageLimit, detail: status, at: updatedAt)
        }
    }
}
