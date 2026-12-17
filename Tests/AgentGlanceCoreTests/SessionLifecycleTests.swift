import Foundation
import Testing
@testable import AgentGlanceCore

@MainActor
struct SessionLifecycleTests {
    let store = SessionStore()
    let key = SessionKey(source: .claude, id: "s1")
    var row: Session { store.sessions[0] }

    @Test(arguments: [Source.claude, .codex])
    func actualProcessExitWithoutSessionEnd(source: Source) throws {
        let host = Process()
        host.executableURL = URL(fileURLWithPath: "/bin/sleep")
        host.arguments = ["30"]
        try host.run()
        defer { if host.isRunning { host.terminate() } }
        var stop = try event("Stop", source: source, pid: host.processIdentifier)
        let start = SessionProcesses.startTime(pid: host.processIdentifier)
        #expect(start != nil)
        stop.processStartedAt = start
        store.apply(stop, now: t0)
        store.reconcileProcesses(now: t0 + 1)
        #expect(row.state == .done)
        #expect(row.processStatus() == .running)
        host.terminate()
        host.waitUntilExit()
        let restored = SessionStore()
        restored.restore(store.snapshot)
        restored.reconcileProcesses(now: t0 + 2)
        let closed = restored.sessions[0]
        #expect(closed.state == .ended && closed.processStatus() == .ended)
        #expect(closed.pid == nil && closed.pidStartedAt == nil)
        #expect(FocusRoute.choose(hasDeepLink: true, appInstalled: true, host: nil, process: closed.processStatus()) == .deepLink)
        #expect(FocusRoute.choose(hasDeepLink: false, appInstalled: true, host: nil, process: closed.processStatus()) == .nothing(.ended))
    }

    @Test(arguments: [Source.claude, .codex])
    func realHooksCloseTheIdleRowInOrder(source: Source) async throws {
        let path = tempSocket()
        let box = EventBox()
        let server = try EventSocketServer(path: path) { box.add($0) }
        server.start()
        defer { server.stop() }
        for name in ["UserPromptSubmit", "Stop", "SessionEnd"] {
            let payload = #"{"hook_event_name":"\#(name)","session_id":"s1"}"#
            let run = try runHook(stdin: payload, socket: path, source: source.rawValue)
            #expect(run.status == 0 && run.stdout.isEmpty)
        }
        for _ in 0..<100 where box.all.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        let events = box.all
        try #require(events.count == 3)
        for (e, state) in zip(events, [SessionState.working, .done, .ended]) {
            #expect(e.source == source && e.pid != nil)
            store.apply(e, now: t0)
            #expect(row.state == state)
        }
    }

    @Test func staleBackgroundScanCannotFollowAResumedSession() throws {
        store.apply(try event("Stop", pid: 42), now: t0)
        let before = row
        store.apply(try event("UserPromptSubmit", pid: 43), now: t0 + 1)
        store.applyBackground(agents: 9, commands: 2, for: key, now: t0 + 2, observed: before)
        #expect(row.backgroundWork == 0 && row.status == "Thinking")
    }

    @Test func lastBackgroundTaskCanFinishDuringPermissionPrompt() throws {
        store.apply(try event("Stop"), now: t0)
        store.applyBackground(agents: 1, commands: 0, for: key, now: t0)
        store.apply(try event("PermissionRequest", tool: "Bash"), now: t0)
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        store.apply(try event("PostToolUse", tool: "Bash"), now: t0)
        #expect(row.state == .done && row.inBackground == nil)
    }

    @Test func appQuestionAndTranscriptErrorAgreeRegardlessOfReadOrder() throws {
        store.apply(try event("Stop"), now: t0)
        let before = row
        let app = ClaudeSessionIndex.AppState(title: nil, turnOpen: false, waitingFor: "Stale?")
        store.applyAppState(app, for: key, now: t0 + 1)
        store.applyTurnState(.usageLimit("Limit"), for: key, now: t0 + 2, observed: before)
        store.applyAppState(app, for: key, now: t0 + 3)
        #expect(row.halt == .usageLimit && row.waitingPerApp == nil)
    }

    @Test func reusedPidAndMissingStartTime() throws {
        var stop = try event("Stop", pid: 100)
        stop.processStartedAt = t0
        store.apply(stop, now: t0)
        store.apply(try event("Stop", session: "missing", pid: 101), now: t0)
        store.apply(try event("Stop", session: "unknown"), now: t0)
        store.reconcileProcesses(now: t0 + 1) { $0 == 100 ? t0 + 0.5 : nil }
        #expect(store.sessions.map(\.state) == [.ended, .ended, .done])
    }

    @Test func closedRowResistsLateSignalsAndResumesCleanly() throws {
        store.apply(try event("UserPromptSubmit", pid: 42), now: t0)
        store.applyBackground(agents: 4, commands: 1, for: key, now: t0)
        store.apply(try event("PermissionRequest", tool: "Bash"), now: t0)
        store.apply(try event("SessionEnd", pid: 42), now: t0 + 1)
        let closed = row
        #expect(closed.state == .ended && closed.backgroundWork == 0 && closed.permissionFor == nil)
        store.apply(try event("Stop"), now: t0 + 2)
        store.apply(try event("PreToolUse", tool: "Agent", pid: 42, agentId: "child"), now: t0 + 2)
        store.applyAppState(.init(title: nil, turnOpen: false, waitingFor: "Old?"), for: key, now: t0 + 2)
        store.applyBackground(agents: 1, commands: 0, for: key, now: t0 + 2)
        store.applyTurnState(.failed("old"), for: key, now: t0 + 2)
        #expect(row == closed)
        store.apply(try event("UserPromptSubmit", pid: 43), now: t0 + 3)
        store.apply(try event("SessionEnd", pid: 42), now: t0 + 4)
        #expect(row.state == .working && row.status == "Thinking" && row.pid == 43)
        #expect(store.sessions.count == 1)
    }

    @Test func archiveEndsClaudeEvenIfHostIsStillAlive() throws {
        store.apply(try event("Stop", pid: 42), now: t0)
        let archived = ClaudeSessionIndex.appState(record: ["isArchived": true])
        store.applyAppState(archived, for: key, now: t0 + 1)
        #expect(row.state == .ended && row.pid == nil)
    }

    @Test func oldCompletionOrErrorCannotSettleANewTurn() throws {
        store.apply(try event("Stop"), now: t0)
        let old = row
        store.apply(try event("UserPromptSubmit"), now: t0 + 1)
        for verdict in [TranscriptSignals.TurnState.ended, .usageLimit("limit"), .failed("error"), .interrupted] {
            store.applyTurnState(verdict, writtenAt: t0, for: key, now: t0 + 2)
            store.applyTurnState(verdict, for: key, now: t0 + 2, observed: old)
            #expect(row.state == .working && row.halt == nil)
        }
    }

    @Test func staleStandingQuestionCannotReplaceCurrentAnswerBox() {
        let state = ClaudeSessionIndex.appState(record: [
            "standingAsk": ["at": 1, "text": "Old?"],
            "answerBox": ["afterUuid": "abc", "ask": "Current?"], "lastAssistantUuid": "abc",
        ])
        #expect(state.waitingFor == "Current?")
    }

    @Test func legacyEndedRowsStayClosedAcrossRelaunch() throws {
        let json = #"{"key":{"source":"claude","id":"s1"},"state":"done","status":"Ended","pid":42}"#
        let old = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        #expect(old.state == .ended && old.pid == nil)
        #expect(try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(old)) == old)
    }

    @Test func failureHookWorksAsFirstEventAndMidTurn() throws {
        let json = #"{"source":"claude","payload":{"hook_event_name":"StopFailure","session_id":"s1","error":"rate_limit","last_assistant_message":"You've hit your 5-hour limit · resets 9:30pm (UTC)"}}"#
        let failure = try JSONDecoder().decode(HookEvent.self, from: Data(json.utf8))
        store.apply(failure, now: t0)
        #expect(row.halt == .usageLimit && row.detail?.contains("9:30pm") == true)
        store.apply(try event("UserPromptSubmit"), now: t0 + 1)
        #expect(row.state == .working && row.halt == nil && row.detail == nil)
        store.apply(try event("PreToolUse", tool: "Agent"), now: t0 + 2)
        store.apply(try event("StopFailure"), now: t0 + 3)
        #expect(row.halt == .error && row.runningAgents == 0)
    }

    @Test func cloudLimitNoticeSurvivesRestoreAndClearsOnNewActivity() throws {
        let line = "You've hit your 5-hour limit · resets 9:30pm (UTC)"
        let payload = ["id": "cse_1", "status_bucket": "completed", "status_line": line, "last_event_at": "2026-12-17T21:00:00Z"]
        let data = try JSONSerialization.data(withJSONObject: ["data": [payload]])
        var c = try #require(CloudSessions.parse(data)?.first)
        store.syncCloud([c], now: c.lastEventAt)
        #expect(row.isHalted && row.halt == .usageLimit && row.status == "Hit usage limit")
        #expect(row.detail == line)
        let old = Session(key: row.key, title: "test", state: .done, status: line, updatedAt: t0)
        let migrated = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(old))
        #expect(migrated.halt == .usageLimit && migrated.detail == line)
        let stale = c
        c = try #require(CloudSessions.session(["id": "cse_1", "status_bucket": "working", "status_line": "Running"]))
        c.lastEventAt = stale.lastEventAt + 1
        store.syncCloud([c], now: c.lastEventAt)
        store.syncCloud([stale], now: c.lastEventAt + 1)
        #expect(row.state == .working && row.halt == nil && row.detail == nil)
    }

    @Test func cloudFailureSignalsDoNotMatchOrdinaryProseOrActiveWork() throws {
        func session(_ bucket: String, _ line: String) throws -> CloudSession {
            try #require(CloudSessions.session(["id": "cse_1", "status_bucket": bucket, "status_line": line]))
        }
        #expect(try session("completed", "Fixed the usage limit parser").halt == nil)
        #expect(try session("working", "You've hit your limit").halt == nil)
        #expect(try session("blocked", "You’ve hit your weekly limit").halt == .usageLimit)
        #expect(try session("failed", "Disconnected").halt == .error)
    }
}
