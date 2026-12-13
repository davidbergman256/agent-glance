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
        let index = sessions.firstIndex { $0.key == key }
        if let index {
            if let path = e.transcriptPath { sessions[index].transcriptPath = path }
            if let cwd = e.cwd, !cwd.isEmpty { sessions[index].cwd = cwd }
            if sessions[index].firstPrompt == nil, let prompt = Titles.promptTitle(e.prompt) {
                sessions[index].firstPrompt = prompt
                if !sessions[index].titleIsFinal { sessions[index].title = prompt }
            }
        }
        if let index {
            let tool = e.toolName ?? ""
            switch e.name {
            case "PreToolUse" where Self.agentTools.contains(tool):
                sessions[index].foregroundAgents = (sessions[index].foregroundAgents ?? 0) + 1
            case "PostToolUse" where Self.agentTools.contains(tool):
                let n = (sessions[index].foregroundAgents ?? 0) - 1
                sessions[index].foregroundAgents = n > 0 ? n : nil
            case "UserPromptSubmit", "Stop", "SessionEnd":
                sessions[index].foregroundAgents = nil
            default: break
            }
        }
        if e.name == "SessionEnd" {
            // The agent process closed (app quit, session unloaded). Keep the row; just make
            // sure it doesn't keep claiming to work.
            if let index {
                sessions[index].backgroundAgents = nil
                sessions[index].backgroundCommands = nil
            }
            if let index, sessions[index].state != .done {
                sessions[index].state = .done
                sessions[index].status = "Ended"
                sessions[index].awaitingAnswer = false
                sessions[index].inBackground = nil
                sessions[index].detail = nil
                sessions[index].updatedAt = now
            }
            if index != nil { changed() }
            return
        }
        guard var next = Self.transition(e, current: index.map { sessions[$0] }) else {
            if index != nil { changed() }
            return
        }
        var inBackground: Bool?
        if let i = index {
            let s = sessions[i]
            // While subagents run, their own tool calls arrive here too: show how many are
            // running instead of whichever tool one of them just used.
            if next.state == .working, s.runningAgents > 0 {
                next.status = Self.agentLabel(s.runningAgents)
            }
            // After the turn ended, tool calls from async subagents are background work, not a
            // new turn: keep the row marked as such (only a new prompt starts a turn).
            if next.state == .working, s.inBackground == true, e.name == "PreToolUse" || e.name == "PostToolUse" {
                next.status = Self.backgroundLabel(agents: s.runningAgents, commands: s.backgroundCommands ?? 0)
                inBackground = true
            }
            // The turn ended but async subagents or background commands still run.
            if next.state == .done, !next.awaitingAnswer,
               (s.backgroundAgents ?? 0) + (s.backgroundCommands ?? 0) > 0 {
                next = Next(state: .working, status: Self.backgroundLabel(agents: s.backgroundAgents ?? 0,
                                                                         commands: s.backgroundCommands ?? 0))
                inBackground = true
            }
        }
        if let i = index {
            sessions[i].state = next.state
            sessions[i].status = Self.truncate(next.status)
            sessions[i].detail = next.state.needsUser ? next.detail : nil
            sessions[i].halt = nil
            sessions[i].awaitingAnswer = next.awaitingAnswer
            sessions[i].waitingPerApp = nil
            sessions[i].inBackground = inBackground
            sessions[i].updatedAt = now
        } else {
            let prompt = Titles.promptTitle(e.prompt)
            var session = Session(key: key, title: Titles.standIn(prompt: prompt, cwd: e.cwd, source: e.source),
                                  state: next.state, status: Self.truncate(next.status), updatedAt: now,
                                  transcriptPath: e.transcriptPath, awaitingAnswer: next.awaitingAnswer,
                                  cwd: e.cwd, firstPrompt: prompt)
            session.detail = next.state.needsUser ? next.detail : nil
            if e.name == "PreToolUse", Self.agentTools.contains(e.toolName ?? "") { session.foregroundAgents = 1 }
            sessions.append(session)
        }
        changed()
    }

    /// `final`: the title came from the agent app itself, so it needn't be looked up again
    /// (it is still refreshed now and then to pick up renames).
    public func setTitle(_ title: String, for key: SessionKey, final: Bool = true) {
        guard let i = sessions.firstIndex(where: { $0.key == key }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, sessions[i].title != trimmed || sessions[i].titleIsFinal != final else { return }
        if sessions[i].titleIsFinal && !final { return }  // never replace a real title with a stand-in
        sessions[i].title = trimmed
        sessions[i].titleIsFinal = final
        changed()
    }

    /// The Claude app's view of a finished turn: when it says the session waits on you, a
    /// green row turns yellow with what it needs; when that clears, it turns green again.
    /// Running turns are left to the hooks.
    public func applyAppState(_ app: ClaudeSessionIndex.AppState, for key: SessionKey, now: Date) {
        guard let i = sessions.firstIndex(where: { $0.key == key }), !app.turnOpen else { return }
        if let need = app.waitingFor {
            guard sessions[i].state == .done || sessions[i].waitingPerApp == true
                    || sessions[i].inBackground == true else { return }
            let status = Self.truncate(need.isEmpty ? "Waiting for your answer" : need)
            guard sessions[i].state != .question || sessions[i].status != status else { return }
            sessions[i].state = .question
            sessions[i].status = status
            sessions[i].detail = need.isEmpty ? nil : need
            sessions[i].waitingPerApp = true
            sessions[i].inBackground = nil
            sessions[i].updatedAt = now
            changed()
        } else if sessions[i].waitingPerApp == true {
            sessions[i].state = .done
            sessions[i].status = "Done"
            sessions[i].waitingPerApp = nil
            sessions[i].inBackground = nil
            sessions[i].updatedAt = now
            changed()
        }
    }

    /// Async subagents and background commands still running, from the transcript. During a
    /// turn the row says how many subagents run (instead of their tool calls); after the turn
    /// a green row stays working ("3 subagents", "2 tasks in background") until all of it
    /// finishes, then turns green again. Red and yellow rows are left alone.
    public func applyBackground(agents: Int, commands: Int, for key: SessionKey, now: Date) {
        guard let i = sessions.firstIndex(where: { $0.key == key }) else { return }
        var s = sessions[i]
        s.backgroundAgents = agents > 0 ? agents : nil
        s.backgroundCommands = commands > 0 ? commands : nil
        if s.state == .working && s.inBackground != true {
            // A turn is running: only the label changes.
            if s.runningAgents > 0 {
                s.status = Self.agentLabel(s.runningAgents)
            } else if Self.isAgentLabel(s.status) {
                s.status = "Thinking"
            }
        } else if agents + commands > 0 {
            if s.state == .done || s.inBackground == true {
                let status = Self.backgroundLabel(agents: agents, commands: commands)
                if s.state != .working || s.status != status { s.updatedAt = now }
                s.state = .working
                s.status = status
                s.inBackground = true
            }
        } else if s.inBackground == true {
            s.state = .done
            s.status = "Done"
            s.inBackground = nil
            s.updatedAt = now
        }
        if s != sessions[i] {
            sessions[i] = s
            changed()
        }
    }

    /// Kept for callers that only know a total (counted as background commands).
    public func applyBackground(running: Int, for key: SessionKey, now: Date) {
        applyBackground(agents: 0, commands: running, for: key, now: now)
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

    /// Called when the transcript shows the turn stopped on a usage limit or an error (Codex
    /// sends no hook then; Claude Code sends `Stop`, so a green row can be marked too).
    public func markHalted(_ key: SessionKey, _ halt: Halt, message: String?, now: Date) {
        guard let i = sessions.firstIndex(where: { $0.key == key }), !sessions[i].state.needsUser,
              sessions[i].inBackground != true, sessions[i].halt != halt else { return }
        sessions[i].state = .done
        sessions[i].status = halt == .usageLimit ? "Hit usage limit" : "Stopped by an error"
        sessions[i].halt = halt
        sessions[i].detail = message
        sessions[i].awaitingAnswer = false
        sessions[i].foregroundAgents = nil
        sessions[i].updatedAt = now
        changed()
    }

    /// Called when the transcript shows the user denied a permission or stopped the turn.
    public func markInterrupted(_ key: SessionKey, now: Date) {
        guard let i = sessions.firstIndex(where: { $0.key == key }), sessions[i].state != .done else { return }
        sessions[i].state = .done
        sessions[i].status = "Stopped"
        sessions[i].awaitingAnswer = false
        sessions[i].foregroundAgents = nil
        sessions[i].detail = nil
        sessions[i].updatedAt = now
        changed()
    }

    /// Called when the transcript shows the turn finished but no `Stop` hook reached the app
    /// (for example because it wasn't running then).
    public func markTurnEnded(_ key: SessionKey, now: Date) {
        guard let i = sessions.firstIndex(where: { $0.key == key }), sessions[i].state == .working,
              !sessions[i].awaitingAnswer else { return }
        let s = sessions[i]
        if (s.backgroundAgents ?? 0) + (s.backgroundCommands ?? 0) > 0 {
            // The turn is over but async subagents or background commands still run.
            guard s.inBackground != true else { return }
            sessions[i].status = Self.backgroundLabel(agents: s.backgroundAgents ?? 0, commands: s.backgroundCommands ?? 0)
            sessions[i].inBackground = true
        } else {
            sessions[i].state = .done
            sessions[i].status = "Done"
        }
        sessions[i].updatedAt = now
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
            let status = Self.truncate(c.status)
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
        case "PostToolUse":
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
