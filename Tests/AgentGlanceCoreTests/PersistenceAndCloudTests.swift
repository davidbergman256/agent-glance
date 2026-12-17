import Foundation
import Testing
@testable import AgentGlanceCore

struct PersistenceTests {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ag-\(UUID().uuidString).json")

    func snapshot(boot: Double) -> Persistence.Snapshot {
        let s = Session(key: SessionKey(source: .claude, id: "a"), title: "T", state: .done, status: "Done",
                        updatedAt: Date(timeIntervalSince1970: 100), cwd: "/x", titleIsFinal: true)
        return Persistence.Snapshot(bootTime: boot, sessions: [s], dismissedCloud: ["cse_1": Date(timeIntervalSince1970: 5)])
    }

    @Test func roundTripsWithinTheSameBoot() {
        Persistence.save(snapshot(boot: 1000), to: url)
        #expect(Persistence.load(from: url, bootTime: 1000.5) == snapshot(boot: 1000))
    }

    @Test func discardedAfterARestart() {
        Persistence.save(snapshot(boot: 1000), to: url)
        #expect(Persistence.load(from: url, bootTime: 5000) == nil)
    }

    @Test func bootTimeIsInThePast() {
        let boot = Persistence.bootTime()
        #expect(boot > 0 && boot < Date().timeIntervalSince1970)
    }
}

struct TitleTests {
    @Test func promptTitleDropsSystemBlocks() {
        #expect(Titles.promptTitle("<system-reminder>x\ny</system-reminder>\nfix the bug") == "fix the bug")
        #expect(Titles.promptTitle("<system-reminder>only</system-reminder>") == nil)
        #expect(Titles.promptTitle("   ") == nil)
        #expect(Titles.promptTitle(nil) == nil)
    }

    @Test func standInSkipsScratchFolders() {
        #expect(Titles.standIn(prompt: nil, cwd: "/a/scratch-2026-12-08-d6ac1c", source: .claude) == "New Claude Code session")
        #expect(Titles.standIn(prompt: nil, cwd: "/a/site", source: .codex) == "Session in site")
        #expect(Titles.standIn(prompt: "hi there", cwd: "/a/site", source: .codex) == "hi there")
    }
}

@MainActor
struct CloudTests {
    let store = SessionStore()
    /// 2026-12-09T22:00Z: cloud following starts here.
    let now = Date(timeIntervalSince1970: 1_796_853_600)

    func row(_ id: String, bucket: String, worker: String = "idle", status: String = "active",
             kind: String = "anthropic_cloud", at: String = "2026-12-09T22:14:08.179525Z", line: String? = "doing it") -> [String: Any] {
        var r: [String: Any] = ["id": id, "title": "Title \(id)", "status": status, "worker_status": worker,
                                "status_bucket": bucket, "environment_kind": kind, "last_event_at": at]
        if let line { r["status_line"] = line }
        return r
    }

    func parse(_ rows: [[String: Any]]) throws -> [CloudSession] {
        try #require(CloudSessions.parse(try JSONSerialization.data(withJSONObject: ["data": rows])))
    }

    @Test func mapsStatesAndSkipsBridge() throws {
        let s = try parse([
            row("a", bucket: "working", worker: "running"),
            row("b", bucket: "blocked"),
            row("c", bucket: "completed", line: nil),
            row("d", bucket: "working", worker: "requires_action"),
            row("e", bucket: "completed", kind: "bridge"),
        ])
        #expect(s.map(\.id) == ["a", "b", "c", "d"])
        #expect(s.map(\.state) == [.working, .question, .done, .permission])
        #expect(s[2].status == "Done")
        #expect(s[0].status == "doing it")
        #expect(s[0].lastEventAt > Date(timeIntervalSince1970: 1_796_000_000))
    }

    @Test func showsActiveOrRecentOnly() throws {
        let old = "2020-01-01T00:00:00Z"
        store.syncCloud(try parse([
            row("work", bucket: "working", worker: "running", at: old),
            row("oldDone", bucket: "completed", at: old),
            row("oldBlocked", bucket: "blocked", at: "2026-12-03T21:10:06Z"),
            row("newDone", bucket: "completed"),
            row("arch", bucket: "completed", status: "archived"),
        ]), now: now)
        #expect(store.sessions.map(\.key.id) == ["work", "newDone"])
        #expect(store.sessions.allSatisfy { $0.key.source == .cloud && $0.titleIsFinal })
    }

    @Test func finishedCloudSessionStaysUntilDismissedThenReturnsOnActivity() throws {
        store.syncCloud(try parse([row("a", bucket: "working", worker: "running")]), now: now)
        store.syncCloud(try parse([row("a", bucket: "completed")]), now: now)
        #expect(store.sessions.first?.state == .done)
        store.dismiss(SessionKey(source: .cloud, id: "a"))
        store.syncCloud(try parse([row("a", bucket: "completed")]), now: now)
        #expect(store.sessions.isEmpty)
        store.syncCloud(try parse([row("a", bucket: "working", worker: "running", at: "2026-12-09T23:00:00Z")]), now: now)
        #expect(store.sessions.first?.state == .working)
    }

    @Test func archivingRemovesTheRow() throws {
        store.syncCloud(try parse([row("a", bucket: "working", worker: "running")]), now: now)
        store.syncCloud(try parse([row("a", bucket: "completed", status: "archived")]), now: now)
        #expect(store.sessions.isEmpty)
    }

    @Test func cloudDeepLinkOpensTheClaudeApp() {
        let s = Session(key: SessionKey(source: .cloud, id: "cse_1"), title: "T", state: .done, status: "", updatedAt: .distantPast)
        #expect(DeepLinks.url(for: s, claudeLocalId: nil)?.absoluteString == "claude://claude.ai/epitaxy/cse_1")
        #expect(DeepLinks.bundleId(.cloud) == "com.anthropic.claudefordesktop")
    }
}


struct CloudTasksTests {
    func page(_ payloads: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["data": payloads.map { ["created_at": "2026-12-17T10:00:00Z", "payload": $0] }])
    }
    func agent(_ i: Int, _ state: String, error: Any? = nil) -> [String: Any] {
        var e: [String: Any] = ["type": "workflow_agent", "index": i, "label": "hunt-\(i)", "state": state]
        if let error { e["error"] = error }
        return e
    }
    func progress(_ task: String, _ agents: [[String: Any]]) -> [String: Any] {
        ["type": "system", "subtype": "task_progress", "task_id": task,
         "workflow_progress": [["type": "workflow_phase", "index": 1, "title": "Hunt"]] + agents]
    }

    /// Newest first: each run's newest snapshot counts; older snapshots and ended runs don't.
    @Test func countsRunningWorkflowAgentsFromTheNewestSnapshot() {
        let running = (1...14).map { agent($0, $0 % 2 == 0 ? "progress" : "start") }
        let data = page([
            progress("w2", running + [agent(15, "done"), agent(16, "progress", error: "boom"), agent(17, "progress", error: NSNull())]),
            ["type": "system", "subtype": "task_started", "task_id": "a1", "task_type": "local_agent", "is_backgrounded": true],
            ["type": "system", "subtype": "task_started", "task_id": "a2", "task_type": "local_agent", "is_backgrounded": false],
            ["type": "system", "subtype": "task_notification", "task_id": "w1", "status": "completed"],
            progress("w2", [agent(1, "progress")]),  // older snapshot of w2
            progress("w1", (1...6).map { agent($0, "progress") }),  // ended run
            ["type": "system", "subtype": "task_started", "task_id": "w2", "task_type": "local_workflow"],
        ])
        #expect(CloudTasks.runningAgents(eventsPage: data) == 15 + 1)
    }

    @Test func stoppedRunAndUnrecognizedPages() {
        let data = page([
            ["type": "system", "subtype": "task_updated", "task_id": "w1", "patch": ["status": "killed"]],
            progress("w1", [agent(1, "progress")]),
        ])
        #expect(CloudTasks.runningAgents(eventsPage: data) == 0)
        #expect(CloudTasks.runningAgents(eventsPage: Data("{}".utf8)) == nil)
        #expect(CloudTasks.runningAgents(eventsPage: page([])) == 0)
    }

    @Test func eventsURLAsksForSystemMessagesOnly() throws {
        let url = try #require(CloudTasks.eventsURL(sessionId: "session_01JSbkCKCpwSceHUJBi3aSaP"))
        #expect(url.host == "api.anthropic.com")
        #expect(url.path == "/v1/code/sessions/session_01JSbkCKCpwSceHUJBi3aSaP/events")
        #expect(url.query?.contains("exclude_types=assistant") == true)
        #expect(url.query?.contains("exclude_types=system") == false)
        #expect(CloudTasks.eventsURL(sessionId: "../x") == nil)
        #expect(CloudTasks.eventsURL(sessionId: "a/b") == nil)
    }
}

@MainActor
struct CloudAgentLabelTests {
    @Test func workingCloudRowShowsItsSubagents() {
        let store = SessionStore()
        var c = CloudSession(id: "cse_1", title: "Loop", state: .working, status: "inspecting hunt", lastEventAt: Date(), archived: false)
        c.agents = 21
        store.syncCloud([c], now: Date())
        #expect(store.sessions[0].status == "21 subagents")
        c.agents = 0
        store.syncCloud([c], now: Date())
        #expect(store.sessions[0].status == "inspecting hunt")
        c.agents = 3
        c.state = .question
        c.status = "Waiting for you"
        store.syncCloud([c], now: Date())
        #expect(store.sessions[0].status == "Waiting for you")
    }
}
