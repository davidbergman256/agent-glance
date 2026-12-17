import Foundation
import Observation

/// The live table of sessions. Every hook event replaces the session's state, so a red or
/// yellow row can never get stuck once the agent moves on.
///
/// Rows are never removed on their own: only `dismiss` (the row's close button) removes one.
/// The table is saved after every change and reloaded on launch until the Mac restarts.
@Observable @MainActor
public final class SessionStore {
    public private(set) var sessions: [Session] = []
    /// Cloud sessions closed by hand, with the activity time they had. One comes back only
    /// when it has new activity.
    public private(set) var dismissedCloud: [String: Date] = [:]
    /// When cloud sessions were first followed (this boot). Older cloud sessions are only
    /// added while they actively run.
    public private(set) var cloudSince: Date?
    /// Grace before `cloudSince`, so a session that just finished still shows up.
    static let cloudGrace: TimeInterval = 30 * 60
    /// Called after every change (the app saves the table there).
    @ObservationIgnored public var didChange: (() -> Void)?

    static let statusLimit = 80

    public init() {}

    public var showsSectionHeadings: Bool { Set(sessions.map(\.key.source)).count > 1 }

    /// The session the pill's mic should dictate into.
    public var mostRecentAttention: Session? {
        sessions.filter(\.state.needsUser).max { $0.updatedAt < $1.updatedAt }
            ?? sessions.max { $0.updatedAt < $1.updatedAt }
    }

    public var snapshot: Persistence.Snapshot {
        Persistence.Snapshot(bootTime: Persistence.bootTime(), sessions: sessions, dismissedCloud: dismissedCloud,
                             cloudSince: cloudSince)
    }

    public func restore(_ snapshot: Persistence.Snapshot) {
        sessions = snapshot.sessions
        dismissedCloud = snapshot.dismissedCloud
        cloudSince = snapshot.cloudSince
    }

    public func apply(_ e: HookEvent, now: Date) {
        let key = SessionKey(source: e.source, id: e.sessionId)
        guard let i = sessions.firstIndex(where: { $0.key == key }) else {
            // A new row: only events that say what the session is doing create one.
            guard e.name != "SessionEnd", let next = Self.transition(e, current: nil) else { return }
            let prompt = Titles.promptTitle(e.prompt)
            var session = Session(key: key, title: Titles.standIn(prompt: prompt, cwd: e.cwd, source: e.source),
                                  state: next.state, status: Self.truncate(next.status), updatedAt: now,
                                  transcriptPath: e.transcriptPath, awaitingAnswer: next.awaitingAnswer,
                                  cwd: e.cwd, firstPrompt: prompt)
            session.detail = next.state.needsUser ? next.detail : nil
            session.foregroundAgents = Self.agentDelta(e) > 0 ? 1 : nil
            session.permissionFor = e.name == "PermissionRequest" && next.state == .permission ? Self.toolKey(e) : nil
            session.turnStartedAt = e.name == "UserPromptSubmit" ? now : nil
            if e.name == "PreToolUse", Self.asyncQuestionTools.contains(e.toolName ?? "") {
                session.pendingAsk = Ask(status: session.status, detail: session.detail)
            }
            session.pid = e.pid
            session.pidStartedAt = e.processStartedAt
            sessions.append(session)
            changed()
            return
        }
        update(i) { s in
            if let path = e.transcriptPath { s.transcriptPath = path }
            if let cwd = e.cwd, !cwd.isEmpty { s.cwd = cwd }
            if let pid = e.pid, pid != s.pid || e.processStartedAt != s.pidStartedAt {
                s.pid = pid
                s.pidStartedAt = e.processStartedAt
            }
            if s.firstPrompt == nil, let prompt = Titles.promptTitle(e.prompt) {
                s.firstPrompt = prompt
                if !s.titleIsFinal { s.title = prompt }
            }
            switch e.name {
            case "UserPromptSubmit", "Stop", "SessionEnd": s.foregroundAgents = nil
            default:
                let n = (s.foregroundAgents ?? 0) + Self.agentDelta(e)
                s.foregroundAgents = n > 0 ? n : nil
            }
            if e.name == "UserPromptSubmit" {
                s.turnStartedAt = now
                s.pendingAsk = nil
            }
            if e.name == "SessionEnd" {
                // The agent process closed (app quit, session unloaded). Keep the row; just
                // make sure it doesn't keep claiming to work.
                s.backgroundAgents = nil
                s.backgroundCommands = nil
                if s.state != .done { s.finish("Ended", at: now) }
                return
            }
            // Red for one tool call while subagents run: their own tool calls arrive here too,
            // and must not hide that the session waits on you. Only that call's own events
            // (approved, then run) clear the red, besides the turn ending.
            if s.state == .permission, let pending = s.permissionFor, s.runningAgents > 0,
               Self.toolEvents.contains(e.name), Self.toolKey(e) != pending {
                return
            }
            // A subagent's tool call after the turn ended (a Workflow or async subagent still
            // running) is not a new turn: leave a finished row alone; the background sweep
            // marks it as background work from the transcript.
            if e.agentId != nil, s.state == .done, s.inBackground != true, Self.toolEvents.contains(e.name) {
                return
            }
            guard var next = Self.transition(e, current: s) else { return }
            var inBackground: Bool?
            // While subagents run, their own tool calls arrive here too: show how many are
            // running instead of whichever tool one of them just used.
            if next.state == .working, s.runningAgents > 0 { next.status = Self.agentLabel(s.runningAgents) }
            // After the turn ended, tool calls from async subagents are background work, not a
            // new turn: keep the row marked as such (only a new prompt starts a turn).
            if next.state == .working, s.inBackground == true, Self.toolEvents.contains(e.name) {
                next.status = Self.backgroundLabel(agents: s.runningAgents, commands: s.backgroundCommands ?? 0)
                inBackground = true
            }
            // Codex's async question: its card still waits once the turn is over.
            if e.name == "PreToolUse", Self.asyncQuestionTools.contains(e.toolName ?? "") {
                s.pendingAsk = Ask(status: Self.truncate(next.status), detail: next.detail)
            }
            if next.state == .done, let ask = s.pendingAsk {
                next = Next(state: .question, status: ask.status, awaitingAnswer: true, detail: ask.detail)
            }
            // The turn ended but async subagents or background commands still run.
            if next.state == .done, !next.awaitingAnswer, s.backgroundWork > 0 {
                next = Next(state: .working, status: Self.backgroundLabel(agents: s.backgroundAgents ?? 0,
                                                                         commands: s.backgroundCommands ?? 0))
                inBackground = true
            }
            // Red or yellow in the middle of background work: back to it once answered.
            if next.state.needsUser, s.inBackground == true { inBackground = true }
            s.state = next.state
            s.status = Self.truncate(next.status)
            s.detail = next.state.needsUser ? next.detail : nil
            s.halt = nil
            s.awaitingAnswer = next.awaitingAnswer
            s.waitingPerApp = nil
            s.inBackground = inBackground
            // A new request names its tool call; a notice about the same prompt keeps it.
            s.permissionFor = next.state != .permission ? nil : e.name == "PermissionRequest" ? Self.toolKey(e) : s.permissionFor
            s.updatedAt = now
        }
    }

    /// Hook events about one tool call.
    static let toolEvents: Set<String> = ["PreToolUse", "PostToolUse", "PostToolUseFailure"]

    /// Identifies a tool call across its permission request and its own Pre/PostToolUse: the
    /// tool and what it acts on (only that, so extra input fields can't make them differ).
    static func toolKey(_ e: HookEvent) -> String {
        let input = e.toolInput
        let target = input?["command"]?.string ?? input?["file_path"]?.string ?? input?["url"]?.string ?? ""
        return (e.toolName ?? "") + "\u{0}" + target
    }

    /// +1 when a subagent starts in the foreground, -1 when it returns.
    static func agentDelta(_ e: HookEvent) -> Int {
        guard agentTools.contains(e.toolName ?? "") else { return 0 }
        return e.name == "PreToolUse" ? 1 : e.name == "PostToolUse" || e.name == "PostToolUseFailure" ? -1 : 0
    }

    /// `final`: the title came from the agent app itself, so it needn't be looked up again
    /// (it is still refreshed now and then to pick up renames).
    public func setTitle(_ title: String, for key: SessionKey, final: Bool = true) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(key) { s in
            guard final || !s.titleIsFinal else { return }  // never replace a real title with a stand-in
            s.title = trimmed
            s.titleIsFinal = final
        }
    }

    /// The Claude app's view of a finished turn: when it says the session waits on you, a
    /// green row turns yellow with what it needs; when that clears, it turns green again.
    /// Running turns are left to the hooks.
    public func applyAppState(_ app: ClaudeSessionIndex.AppState, for key: SessionKey, now: Date) {
        guard !app.turnOpen else { return }
        update(key) { s in
            if let need = app.waitingFor {
                guard s.waitingPerApp == true || !s.state.needsUser && (s.state == .done || s.inBackground == true)
                else { return }
                let status = Self.truncate(need.isEmpty ? "Waiting for your answer" : need)
                guard s.state != .question || s.status != status else { return }
                s.state = .question
                s.status = status
                s.detail = need.isEmpty ? nil : need
                s.waitingPerApp = true
                s.inBackground = nil
                s.halt = nil
                s.updatedAt = now
            } else if s.waitingPerApp == true {
                s.finish("Done", at: now)
            }
        }
    }

    /// Async subagents and background commands still running, from the transcript. During a
    /// turn the row says how many subagents run (instead of their tool calls); after the turn
    /// a green row stays working ("3 subagents", "2 tasks in background") until all of it
    /// finishes, then turns green again. Red and yellow rows are left alone.
    public func applyBackground(agents: Int, commands: Int, for key: SessionKey, now: Date) {
        update(key) { s in
            s.backgroundAgents = agents > 0 ? agents : nil
            s.backgroundCommands = commands > 0 ? commands : nil
            if s.state.needsUser { return }  // red and yellow rows are left to the hooks
            if s.state == .working && s.inBackground != true {
                // A turn is running: only the label changes.
                if s.runningAgents > 0 {
                    s.status = Self.agentLabel(s.runningAgents)
                } else if Self.isAgentLabel(s.status) {
                    s.status = "Thinking"
                }
            } else if agents + commands > 0 {
                guard s.state == .done || s.inBackground == true else { return }
                let status = Self.backgroundLabel(agents: agents, commands: commands)
                if s.state != .working || s.status != status { s.updatedAt = now }
                s.state = .working
                s.status = status
                s.inBackground = true
                s.halt = nil
            } else if s.inBackground == true {
                s.finish("Done", at: now)
            }
        }
    }

    static func agentLabel(_ n: Int) -> String { n == 1 ? "1 subagent" : "\(n) subagents" }

    static func isAgentLabel(_ status: String) -> Bool {
        status.hasSuffix(" subagent") || status.hasSuffix(" subagents") || status.contains(" subagents · ")
            || status.contains(" subagent · ")
    }

    static func backgroundLabel(agents: Int, commands: Int) -> String {
        let tasks = commands == 1 ? "1 task in background" : "\(commands) tasks in background"
        if agents == 0 { return tasks }
        if commands == 0 { return agentLabel(agents) }
        return agentLabel(agents) + " · " + (commands == 1 ? "1 task" : "\(commands) tasks")
    }

    /// The next session to jump to with the shortcut: sessions waiting on you, the one waiting
    /// longest first, cycling on from `last`; with none waiting, the most recently finished.
    public func nextAttention(after last: SessionKey?) -> Session? {
        let waiting = sessions.filter(\.state.needsUser).sorted { $0.updatedAt < $1.updatedAt }
        if !waiting.isEmpty {
            guard let last, let i = waiting.firstIndex(where: { $0.key == last }) else { return waiting[0] }
            return waiting[(i + 1) % waiting.count]
        }
        return sessions.filter { $0.state == .done }.max { $0.updatedAt < $1.updatedAt }
    }

    /// What the transcript says about a turn no hook reported the end of (or, for a `Stop`,
    /// why it stopped). Red and yellow rows are left to the hooks.
    public func applyTurnState(_ verdict: TranscriptSignals.TurnState, writtenAt: Date? = nil, for key: SessionKey, now: Date) {
        switch verdict {
        case .ended: markTurnEnded(key, now: now)
        case .interrupted: markInterrupted(key, writtenAt: writtenAt, now: now)
        case .usageLimit(let message): markHalted(key, .usageLimit, message: message, now: now)
        case .failed(let message): markHalted(key, .error, message: message, now: now)
        case .unknown: break
        }
    }

    /// Called when the transcript shows the turn stopped on a usage limit or an error (Codex
    /// sends no hook then; Claude Code sends `Stop`, so a green row can be marked too).
    public func markHalted(_ key: SessionKey, _ halt: Halt, message: String?, now: Date) {
        update(key) { s in
            guard !s.state.needsUser, s.inBackground != true, s.halt != halt else { return }
            s.finish(halt == .usageLimit ? "Hit usage limit" : "Stopped by an error", halt: halt, detail: message, at: now)
        }
    }

    /// Called when the transcript shows the user denied a permission or stopped the turn.
    /// `writtenAt`: when the interrupt was written; one from before the current turn's prompt
    /// (Esc, then a new prompt before the check ran) is ignored.
    public func markInterrupted(_ key: SessionKey, writtenAt: Date? = nil, now: Date) {
        update(key) { s in
            guard s.state != .done else { return }
            if let writtenAt, let started = s.turnStartedAt, writtenAt < started { return }
            s.finish("Stopped", at: now)
        }
    }

    /// Called when the transcript shows the turn finished but no `Stop` hook reached the app
    /// (for example because it wasn't running then).
    public func markTurnEnded(_ key: SessionKey, now: Date) {
        update(key) { s in
            guard s.state == .working, !s.awaitingAnswer, s.inBackground != true else { return }
            if let ask = s.pendingAsk {
                // Codex's async question still waits.
                s.state = .question
                s.status = ask.status
                s.detail = ask.detail
                s.awaitingAnswer = true
                s.updatedAt = now
            } else if s.backgroundWork > 0 {
                // The turn is over but async subagents or background commands still run.
                s.status = Self.backgroundLabel(agents: s.backgroundAgents ?? 0, commands: s.backgroundCommands ?? 0)
                s.inBackground = true
                s.updatedAt = now
            } else {
                s.finish("Done", at: now)
            }
        }
    }

    /// The session's process is gone (closed window, crash, killed) without a `SessionEnd`
    /// reaching the app: whatever the row showed, nothing runs or waits there any more.
    public func processEnded(_ key: SessionKey, now: Date) {
        update(key) { s in
            s.pid = nil
            s.pidStartedAt = nil
            s.backgroundAgents = nil
            s.backgroundCommands = nil
            guard s.state != .done || s.inBackground == true else { return }
            s.finish("Ended", at: now)
        }
    }

    /// Changes one row in place; saves only when something actually changed.
    private func update(_ key: SessionKey, _ body: (inout Session) -> Void) {
        guard let i = sessions.firstIndex(where: { $0.key == key }) else { return }
        update(i, body)
    }

    private func update(_ i: Int, _ body: (inout Session) -> Void) {
        var s = sessions[i]
        body(&s)
        guard s != sessions[i] else { return }
        sessions[i] = s
        changed()
    }

    /// The row's close button. A hook session comes back with its next event; a cloud session
    /// when it has new activity.
    public func dismiss(_ key: SessionKey) {
        guard let i = sessions.firstIndex(where: { $0.key == key }) else { return }
        if key.source == .cloud { dismissedCloud[key.id] = sessions[i].cloudActivity ?? sessions[i].updatedAt }
        sessions.remove(at: i)
        changed()
    }

    /// Merges a fresh cloud listing. A cloud session is added while it runs, or once it has
    /// activity after cloud sessions started being followed; it then stays, like any row,
    /// until it is closed or archived.
    public func syncCloud(_ cloud: [CloudSession], now: Date) {
        var dirty = false
        if cloudSince == nil { cloudSince = now; dirty = true }
        let since = (cloudSince ?? now).addingTimeInterval(-Self.cloudGrace)
        for c in cloud {
            let key = SessionKey(source: .cloud, id: c.id)
            let index = sessions.firstIndex { $0.key == key }
            if c.archived {
                if let index { sessions.remove(at: index); dirty = true }
                continue
            }
            if let dismissedAt = dismissedCloud[c.id] {
                if c.lastEventAt <= dismissedAt { continue }
                dismissedCloud[c.id] = nil
                dirty = true
            }
            // A working session running subagents says how many, as a local one does.
            let status = Self.truncate(c.state == .working && (c.agents ?? 0) > 0 ? Self.agentLabel(c.agents ?? 0) : c.status)
            if let i = index {
                var s = sessions[i]
                s.title = c.title
                s.titleIsFinal = true
                if s.state != c.state || s.status != status {
                    s.state = c.state
                    s.status = status
                    s.updatedAt = now
                }
                s.cloudActivity = c.lastEventAt
                if s != sessions[i] { sessions[i] = s; dirty = true }
            } else if c.state == .working || c.state == .permission || c.lastEventAt >= since {
                sessions.append(Session(key: key, title: c.title, state: c.state, status: status,
                                        updatedAt: min(now, c.lastEventAt == .distantPast ? now : c.lastEventAt),
                                        titleIsFinal: true, cloudActivity: c.lastEventAt))
                dirty = true
            }
        }
        if dirty { changed() }
    }

    private func changed() { didChange?() }

    // MARK: - Event mapping

    static let questionTools: Set<String> = ["AskUserQuestion", "request_user_input", "request_user_input_async"]
    /// Question tools that return before the user answers (the card keeps waiting).
    static let asyncQuestionTools: Set<String> = ["request_user_input_async"]
    static let shellTools: Set<String> = ["Bash", "shell", "exec_command", "local_shell"]
    static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch"]

    struct Next {
        var state: SessionState
        var status: String
        var awaitingAnswer = false
        /// The untruncated text behind a red or yellow status.
        var detail: String?
    }

    /// Tools that run a subagent.
    static let agentTools: Set<String> = ["Agent", "Task"]

    /// Returns the row's next state, or nil when the event doesn't change it.
    static func transition(_ e: HookEvent, current: Session?) -> Next? {
        let tool = e.toolName ?? ""
        let waiting = current?.awaitingAnswer == true
        switch e.name {
        case "UserPromptSubmit":
            return Next(state: .working, status: "Thinking")
        case "PostToolUse", "PostToolUseFailure":
            if waiting, let current {
                return Next(state: current.state, status: current.status, awaitingAnswer: true, detail: current.detail)
            }
            return Next(state: .working, status: "Thinking")
        case "PreToolUse":
            if questionTools.contains(tool) {
                return Next(state: .question, status: questionStatus(e), awaitingAnswer: asyncQuestionTools.contains(tool),
                            detail: questionDetail(e))
            }
            return Next(state: .working, status: toolStatus(tool, input: e.toolInput))
        case "PermissionRequest":
            if questionTools.contains(tool) {
                return Next(state: .question, status: questionStatus(e), awaitingAnswer: waiting, detail: questionDetail(e))
            }
            return Next(state: .permission, status: permissionStatus(tool, input: e.toolInput),
                        detail: permissionDetail(tool, input: e.toolInput))
        case "Notification":
            guard e.notificationType == "permission_prompt" else { return nil }
            if let current, current.state.needsUser {
                return Next(state: current.state, status: current.status, awaitingAnswer: current.awaitingAnswer,
                            detail: current.detail)
            }
            return Next(state: .permission, status: "Needs permission", detail: e.message)
        case "Stop":
            if waiting, let current {
                return Next(state: current.state, status: current.status, awaitingAnswer: true, detail: current.detail)
            }
            return Next(state: .done, status: "Done")
        default:
            return nil
        }
    }

    static func questionStatus(_ e: HookEvent) -> String {
        let first = e.toolInput?["questions"]?[0]
        let q = first?["question"]?.string ?? first?["title"]?.string
        return q.map { "Asking: \($0)" } ?? "Asking a question"
    }

    /// Every question with its choices, one per line.
    static func questionDetail(_ e: HookEvent) -> String? {
        guard case .array(let questions)? = e.toolInput?["questions"] else { return nil }
        let lines = questions.compactMap { q -> String? in
            guard let text = q["question"]?.string ?? q["title"]?.string else { return nil }
            var labels: [String] = []
            if case .array(let options)? = q["options"] {
                labels = options.compactMap { $0["label"]?.string ?? $0.string }
            }
            return labels.isEmpty ? text : text + "\n" + labels.map { "· " + $0 }.joined(separator: "\n")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }

    /// The whole command or path a permission is for.
    static func permissionDetail(_ tool: String, input: [String: JSONValue]?) -> String? {
        if let command = input?["command"]?.string {
            let why = input?["description"]?.string.map { "\n" + $0 } ?? ""
            return "\(tool): \(command)" + why
        }
        if let path = input?["file_path"]?.string { return "\(tool): \(path)" }
        if let url = input?["url"]?.string { return "\(tool): \(url)" }
        return nil
    }

    static func toolStatus(_ tool: String, input: [String: JSONValue]?) -> String {
        if shellTools.contains(tool) { return "Running command" }
        if editTools.contains(tool), let path = input?["file_path"]?.string {
            return "Editing \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        return "Using \(tool)"
    }

    static func permissionStatus(_ tool: String, input: [String: JSONValue]?) -> String {
        if let command = input?["command"]?.string { return "Allow \(tool): \(command)" }
        if let path = input?["file_path"]?.string { return "Allow \(tool): \(URL(fileURLWithPath: path).lastPathComponent)" }
        return "Allow \(tool)?"
    }

    static func truncate(_ s: String) -> String {
        let oneLine = s.replacingOccurrences(of: "\n", with: " ")
        guard oneLine.count > statusLimit else { return oneLine }
        return String(oneLine.prefix(statusLimit - 1)) + "…"
    }
}
