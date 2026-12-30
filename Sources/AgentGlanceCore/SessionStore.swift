import Foundation
import Observation

/// The live table of sessions. Hook events, process checks and transcript reads all
/// converge here. Local rows stay until dismissed or the Mac restarts.
@Observable @MainActor
public final class SessionStore {
    public private(set) var sessions: [Session] = []
    /// Cloud sessions closed by hand, with the activity time they had. One comes back only
    /// when it has new activity.
    public private(set) var dismissedCloud: [String: Date] = [:]
    private var dismissedCodex: [String: Date] = [:]
    @ObservationIgnored private var missingWriters: Set<SessionKey> = []
    /// When cloud sessions were first followed (this boot). Older cloud sessions are only
    /// added while they actively run.
    public private(set) var cloudSince: Date?
    public private(set) var codexCloudSince: Date?
    /// Grace before following started, so a session that just finished still shows up. Also how
    /// long a cloud session that stopped on a limit or an error stays in the list.
    static let cloudGrace: TimeInterval = 30 * 60
    /// Called after every change (the app saves the table there).
    @ObservationIgnored public var didChange: (() -> Void)?

    static let statusLimit = 80

    public init() {}

    /// The rows as shown: Claude's, then Codex's, local and cloud together, each in the order
    /// they appeared.
    public var ordered: [Session] {
        sessions.filter { !$0.key.source.isCodex } + sessions.filter(\.key.source.isCodex)
    }

    public var snapshot: Persistence.Snapshot {
        Persistence.Snapshot(bootTime: Persistence.bootTime(), sessions: sessions, dismissedCloud: dismissedCloud,
                             cloudSince: cloudSince, dismissedCodex: dismissedCodex, codexCloudSince: codexCloudSince)
    }

    public func restore(_ snapshot: Persistence.Snapshot) {
        sessions = snapshot.sessions
        dismissedCloud = snapshot.dismissedCloud
        dismissedCodex = snapshot.dismissedCodex
        cloudSince = snapshot.cloudSince
        codexCloudSince = snapshot.codexCloudSince
    }

    public func apply(_ e: HookEvent, now: Date) {
        guard e.source.usesHooks else { return }
        let key = SessionKey(source: e.source, id: e.sessionId)
        if e.name == "SessionEnd" {
            guard e.agentId == nil else { return }
            update(key) { s in
                // A delayed exit from the old host must not close a resumed session.
                if let pid = e.pid, let current = s.pid, pid != current { return }
                if let start = e.processStartedAt, let current = s.pidStartedAt, abs(start.timeIntervalSince(current)) >= 0.001 { return }
                s.endProcess(at: now)
            }
            return
        }
        let index = sessions.firstIndex { $0.key == key }
        let current = index.map { sessions[$0] }
        if let current, !Self.accepts(e, for: current) { return }
        guard let next = Self.transition(e, current: current) else { return }
        if e.source == .codex { dismissedCodex[key.id] = nil }
        var s = current ?? Session(key: key, title: Titles.standIn(prompt: nil, cwd: e.cwd, source: e.source),
                                   state: next.state, status: "", updatedAt: now)
        Self.apply(e, next: next, to: &s, isNew: current == nil, now: now)
        if let index {
            update(index) { $0 = s }
        } else {
            sessions.append(s)
            changed()
        }
    }

    private static func accepts(_ e: HookEvent, for row: Session) -> Bool {
        if e.name == "UserPromptSubmit" { return true }
        if row.state == .ended {
            // Ignore a trailing Stop or subagent event. A resumed session may have
            // missed its prompt while Agent Glance was closed.
            return e.agentId == nil && (e.name == "PreToolUse" || e.name == "PermissionRequest")
        }
        if let start = e.processStartedAt, let known = row.pidStartedAt, start.timeIntervalSince(known) < -0.001 { return false }
        if row.state == .done, e.agentId != nil, toolEvents.contains(e.name) { return false }
        if row.isHalted, e.name == "Stop" { return false }
        return true
    }

    private static func apply(_ e: HookEvent, next: Next, to s: inout Session, isNew: Bool, now: Date) {
        if e.agentId == nil || isNew {
            if let path = e.transcriptPath { s.transcriptPath = path }
            if let cwd = e.cwd, !cwd.isEmpty { s.cwd = cwd }
            if let pid = e.pid {
                if let previous = s.pid, previous != pid {
                    s.codexWriter = nil
                    s.backgroundAgents = nil
                    s.backgroundCommands = nil
                    s.inBackground = nil
                }
                if pid != s.pid || e.processStartedAt != nil { s.pidStartedAt = e.processStartedAt }
                s.pid = pid
            }
        }
        if s.firstPrompt == nil, let prompt = Titles.promptTitle(e.prompt) {
            s.firstPrompt = prompt
            if !s.titleIsFinal { s.title = prompt }
        }
        if let failure = e.failure {
            s.finish(failure.status, halt: failure, detail: e.failureMessage, at: now)
            return
        }
        if next.state == .done {
            completeTurn(&s, now: now)
            return
        }

        let hadAgents = s.runningAgents > 0
        if e.name == "UserPromptSubmit" {
            s.turnStartedAt = now
            s.pendingAsk = nil
            s.foregroundAgents = nil
        } else {
            let n = (s.foregroundAgents ?? 0) + agentDelta(e)
            s.foregroundAgents = n > 0 ? n : nil
        }
        // An unrelated tool call can change the count without answering the permission.
        if s.state == .permission, let pending = s.permissionFor, hadAgents,
           toolEvents.contains(e.name), toolKey(e) != pending { return }

        let background = s.inBackground == true && (toolEvents.contains(e.name) || next.state.needsUser)
        if background, next.state == .working, s.backgroundWork == 0 {
            completeTurn(&s, now: now)
            return
        }
        s.state = next.state
        s.status = truncate(next.status)
        if next.state == .working {
            if background {
                s.status = backgroundLabel(agents: s.runningAgents, commands: s.backgroundCommands ?? 0)
            } else if s.runningAgents > 0 {
                s.status = agentLabel(s.runningAgents)
            }
        }
        s.detail = next.state.needsUser ? next.detail : nil
        s.halt = nil
        s.awaitingAnswer = next.awaitingAnswer
        s.waitingPerApp = nil
        s.inBackground = background ? true : nil
        if next.state != .permission { s.permissionFor = nil }
        else if e.name == "PermissionRequest" { s.permissionFor = toolKey(e) }
        if e.name == "PreToolUse", asyncQuestionTools.contains(e.toolName ?? "") {
            s.pendingAsk = Ask(status: s.status, detail: s.detail)
        }
        s.updatedAt = now
    }

    /// The same completion rules apply whether Stop arrived or the transcript caught it.
    private static func completeTurn(_ s: inout Session, now: Date) {
        let ask = s.pendingAsk
        s.finish("Done", at: now)
        if let ask {
            s.state = .question
            s.status = ask.status
            s.detail = ask.detail
            s.awaitingAnswer = true
            s.pendingAsk = ask
        } else if s.backgroundWork > 0 {
            s.state = .working
            s.status = backgroundLabel(agents: s.backgroundAgents ?? 0, commands: s.backgroundCommands ?? 0)
            s.inBackground = true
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
        if app.archived {
            processEnded(key, now: now)
            return
        }
        guard !app.turnOpen else { return }
        update(key) { s in
            guard s.state != .ended, !s.isHalted else { return }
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
    public func applyBackground(agents: Int, commands: Int, for key: SessionKey, now: Date, observed: Session? = nil) {
        update(key) { s in
            guard s.state != .ended else { return }
            if let observed, !s.sameTurn(as: observed) { return }
            s.backgroundAgents = agents > 0 ? agents : nil
            s.backgroundCommands = commands > 0 ? commands : nil
            // Background observations must never erase the reason the main turn failed.
            if s.state.needsUser || s.isHalted { return }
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
                s.detail = nil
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
        return sessions.filter { $0.state == .done && !$0.isHalted }.max { $0.updatedAt < $1.updatedAt }
    }

    /// What the transcript says about a turn no hook reported the end of (or, for a `Stop`,
    /// why it stopped). Red and yellow rows are left to the hooks.
    public func applyTurnState(_ verdict: TranscriptSignals.TurnState, writtenAt: Date? = nil, for key: SessionKey,
                               now: Date, observed: Session? = nil) {
        guard let row = sessions.first(where: { $0.key == key }), row.state != .ended else { return }
        // Detached reads may finish after a prompt, a host change or another hook.
        if let observed {
            guard row.sameTurn(as: observed) else { return }
            if observed.updatedAt != row.updatedAt && !(verdict.isHalt && row.waitingPerApp == true) { return }
        }
        if let writtenAt, let started = row.turnStartedAt, writtenAt < started { return }
        switch verdict {
        case .ended: markTurnEnded(key, now: now)
        case .interrupted: markInterrupted(key, writtenAt: writtenAt, now: now)
        case .usageLimit(let message): markHalted(key, .usageLimit, message: message, now: now)
        case .failed(let message): markHalted(key, .error, message: message, now: now)
        case .unknown: break
        }
    }

    /// Called when the transcript shows the turn stopped on a usage limit or an error (Codex
    /// can omit Stop, and some Claude versions report a plain Stop before writing the error).
    public func markHalted(_ key: SessionKey, _ halt: Halt, message: String?, now: Date) {
        update(key) { s in
            guard s.state != .ended, !s.state.needsUser || s.waitingPerApp == true,
                  s.inBackground != true, s.halt != halt else { return }
            s.finish(halt.status, halt: halt, detail: message, at: now)
        }
    }

    /// Called when the transcript shows the user denied a permission or stopped the turn.
    /// `writtenAt`: when the interrupt was written; one from before the current turn's prompt
    /// (Esc, then a new prompt before the check ran) is ignored.
    public func markInterrupted(_ key: SessionKey, writtenAt: Date? = nil, now: Date) {
        update(key) { s in
            guard s.state.isActive else { return }
            if let writtenAt, let started = s.turnStartedAt, writtenAt < started { return }
            s.finish("Stopped", at: now)
        }
    }

    /// Called when the transcript shows the turn finished but no `Stop` hook reached the app
    /// (for example because it wasn't running then).
    public func markTurnEnded(_ key: SessionKey, now: Date) {
        update(key) { s in
            guard s.state == .working, !s.awaitingAnswer, s.inBackground != true else { return }
            Self.completeTurn(&s, now: now)
        }
    }

    /// The session's process is gone (closed window, crash, killed) without a `SessionEnd`
    /// reaching the app: whatever the row showed, nothing runs or waits there any more.
    public func processEnded(_ key: SessionKey, now: Date) {
        update(key) { $0.endProcess(at: now) }
    }

    /// Include finished turns. A live, idle session may exit hours after its last Stop.
    public func reconcileProcesses(now: Date, source: Source? = nil, startTime: (Int32) -> Date? = SessionProcesses.startTime) {
        for row in sessions where row.key.source.usesHooks && row.pid != nil {
            if let source, row.key.source != source { continue }
            if row.processStatus(startTime: startTime) == .ended { processEnded(row.key, now: now) }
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
        if key.source.isCloud { dismissedCloud[key.id] = sessions[i].cloudActivity ?? sessions[i].updatedAt }
        if key.source == .codex { dismissedCodex[key.id] = max(Date(), sessions[i].updatedAt) }
        sessions.remove(at: i)
        changed()
    }

    /// Merge by thread ID. Hooks carry richer detail, so only a newer turn boundary
    /// may change the state. Merely finding the same open file isn't a new event.
    /// A question Codex asked, read from its log: yellow until you answer.
    static func askFromRollout(_ row: inout Session, _ question: String, at date: Date) {
        let status = truncate("Asking: " + question)
        guard row.state != .question || row.status != status else { return }
        row.state = .question
        row.status = status
        row.detail = question
        row.awaitingAnswer = true
        row.halt = nil
        row.updatedAt = date
    }

    public func syncCodex(_ snapshot: CodexRollouts.Snapshot, now: Date) {
        for event in snapshot.activity {
            let key = SessionKey(source: .codex, id: event.id)
            guard event.date > (dismissedCodex[event.id] ?? .distantPast) else { continue }
            let index = sessions.firstIndex { $0.key == key }
            let existing = index.map { sessions[$0] }
            // Desktop Codex can reopen an idle file from days ago on startup.
            if existing == nil, event.state != .unknown, now.timeIntervalSince(event.date) > 30 * 60 { continue }
            var row = existing ?? Session(key: key, title: Titles.standIn(prompt: nil, cwd: nil, source: .codex),
                                          state: .working, status: "Working", updatedAt: event.date)
            if existing == nil || event.date > row.updatedAt {
                // An inferred mid-turn item in a bounded tail cannot override
                // richer hook state. Only a real start clears a pending prompt.
                if let start = event.startedAt, existing == nil || start > row.updatedAt {
                    row.finish("Working", at: start)
                    row.state = .working
                    row.turnStartedAt = start
                }
                if row.state == .ended { continue }
                switch event.state {
                case .unknown:
                    if existing == nil { row.turnStartedAt = event.date }
                    if let question = event.question {
                        Self.askFromRollout(&row, question, at: event.date)
                    } else if row.state == .question, row.awaitingAnswer, row.pendingAsk == nil {
                        // Answered (the log says so; hooks would have left a pending ask).
                        row.state = .working
                        row.status = event.status ?? "Thinking"
                        row.detail = nil
                        row.awaitingAnswer = false
                        row.updatedAt = event.date
                    } else if row.state == .working, let status = event.status, status != row.status, row.runningAgents == 0 {
                        row.status = Self.truncate(status)
                        row.updatedAt = event.date
                    }
                case .ended:
                    let answeredInLog = row.state == .question && row.awaitingAnswer && row.pendingAsk == nil
                    if let question = event.question {
                        Self.askFromRollout(&row, question, at: event.date)
                    } else if answeredInLog || (!row.state.needsUser && !row.isHalted) {
                        Self.completeTurn(&row, now: event.date)
                    }
                case .interrupted: row.finish("Stopped", at: event.date)
                case .usageLimit(let message):
                    row.finish(Halt.usageLimit.status, halt: .usageLimit, detail: message, at: event.date)
                case .failed(let message):
                    row.finish(Halt.error.status, halt: .error, detail: message, at: event.date)
                }
            } else if row.state == .ended || (row.pid != nil && row.pid != event.writer.pid) {
                continue
            }
            row.pid = event.writer.pid
            row.pidStartedAt = event.writer.start
            row.transcriptPath = event.writer.path
            row.codexWriter = true
            if let index {
                update(index) { $0 = row }
            } else {
                dismissedCodex[event.id] = nil
                sessions.append(row)
                changed()
            }
        }

        // Require two successful inspections. A transient failure to read a file
        // descriptor or a brief reopen should not end a thread.
        var missing: Set<SessionKey> = []
        for row in sessions where row.codexWriter == true {
            guard let pid = row.pid, snapshot.inspected.contains(pid), let path = row.transcriptPath,
                  !snapshot.openPaths.contains(path) else { continue }
            if missingWriters.contains(row.key) { processEnded(row.key, now: now) }
            else { missing.insert(row.key) }
        }
        missingWriters = missing
    }

    /// Merges a fresh cloud listing. A cloud session is added while it runs, or once it has
    /// activity after cloud sessions started being followed; it then stays, like any row,
    /// until it is closed or archived. One that stopped on a limit or an error is news for
    /// `cloudGrace` only: nothing runs there, and it would otherwise sit in the list for days.
    public func syncCloud(_ cloud: [CloudSession], source: Source = .cloud, now: Date) {
        var dirty = false
        let followedSince = source == .codexCloud ? codexCloudSince : cloudSince
        if followedSince == nil {
            if source == .codexCloud { codexCloudSince = now } else { cloudSince = now }
            dirty = true
        }
        let since = (followedSince ?? now).addingTimeInterval(-Self.cloudGrace)
        if source == .codexCloud {
            // Archived and deleted Codex tasks simply leave the list, which holds the newest.
            let listed = Set(cloud.map(\.id))
            let oldest = cloud.count < CodexCloud.pageSize ? .distantPast : cloud.map(\.lastEventAt).min() ?? .distantPast
            let before = sessions.count
            sessions.removeAll { $0.key.source == source && !listed.contains($0.key.id) && ($0.cloudActivity ?? .distantPast) >= oldest }
            if sessions.count != before { dirty = true }
        }
        for c in cloud {
            let key = SessionKey(source: source, id: c.id)
            let index = sessions.firstIndex { $0.key == key }
            let stale = c.halt != nil && c.lastEventAt != .distantPast
                && now.timeIntervalSince(c.lastEventAt) > Self.cloudGrace
            if c.archived || stale {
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
            if index == nil, c.state != .working, c.state != .permission, c.lastEventAt < since { continue }
            var s = index.map { sessions[$0] } ?? Session(
                key: key, title: c.title, state: c.state, status: status,
                updatedAt: min(now, c.lastEventAt == .distantPast ? now : c.lastEventAt))
            if index != nil {
                if c.lastEventAt != .distantPast, let previous = s.cloudActivity, c.lastEventAt < previous { continue }
                if s.state != c.state || s.status != status || s.halt != c.halt || s.cloudActivity != c.lastEventAt {
                    s.updatedAt = now
                }
            }
            s.title = c.title
            s.titleIsFinal = true
            s.state = c.state
            s.status = status
            s.halt = c.halt
            s.detail = c.detail
            s.cloudActivity = c.lastEventAt
            if let index {
                guard sessions[index] != s else { continue }
                sessions[index] = s
            } else {
                sessions.append(s)
            }
            dirty = true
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
        case "StopFailure":
            guard let failure = e.failure, e.agentId == nil else { return nil }
            return Next(state: .done, status: failure.status)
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
