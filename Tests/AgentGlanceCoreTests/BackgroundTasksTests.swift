import Foundation
import Testing
@testable import AgentGlanceCore

struct BackgroundTasksTests {
    func line(_ obj: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }
    func bash(_ id: String, at t: String = "2026-12-11T14:45:00.000Z") -> String {
        line(["type": "user", "timestamp": t, "toolUseResult": ["stdout": "", "backgroundTaskId": id]])
    }
    func agent(_ id: String) -> String {
        line(["type": "user", "timestamp": "2026-12-11T14:45:00.000Z",
              "toolUseResult": ["isAsync": true, "status": "async_launched", "agentId": id]])
    }
    func notice(_ id: String, _ status: String = "completed") -> String {
        line(["type": "queue-operation", "content": "<task-notification>\n<task-id>\(id)</task-id>\n<status>\(status)</status>"])
    }
    func file(_ lines: [String]) throws -> String {
        let path = NSTemporaryDirectory() + "bg-\(UUID().uuidString).jsonl"
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
    let launchTime = ISODate.parse("2026-12-11T14:45:00.000Z")!

    @Test func launchesWithoutNoticeAreRunning() throws {
        var scan = BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: try file([bash("b1"), agent("a1"), bash("b2"), notice("b2")]))
        #expect(Set(scan.running.keys) == ["b1", "a1"])
                #expect(BackgroundTasks.counts(scan, processStartedAt: launchTime.addingTimeInterval(-60)) == (1, 1))
    }

    /// The Workflow tool's result, as Claude Code writes it: no `agentId`, only `taskId`.
    func workflow(_ id: String) -> String {
        line(["type": "user", "timestamp": "2026-12-11T14:45:00.000Z",
              "toolUseResult": ["status": "async_launched", "taskId": id, "taskType": "local_workflow",
                                "workflowName": "triage", "runId": "wf_abc"]])
    }

    @Test func workflowRunsCountAsSubagentsUntilTheirNotice() throws {
        let path = try file([workflow("w1")])
        var scan = BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: path)
        #expect(Set(scan.running.keys) == ["w1"])
        #expect(BackgroundTasks.counts(scan, processStartedAt: launchTime.addingTimeInterval(-60)) == (1, 0))
        let h = FileHandle(forWritingAtPath: path)!
        h.seekToEndOfFile()
        h.write(Data((notice("w1") + "\n").utf8))
        try h.close()
        BackgroundTasks.update(&scan, path: path)
        #expect(scan.running.isEmpty)
    }

    func workflow(_ id: String, run: String) -> String {
        line(["type": "user", "timestamp": "2026-12-11T14:45:00.000Z",
              "toolUseResult": ["status": "async_launched", "taskId": id, "taskType": "local_workflow",
                                "workflowName": "triage", "runId": run]])
    }

    /// A Workflow with 20 agents launched, 12 through, is 8 subagents, not 1.
    @Test func workflowCountsTheAgentsItsJournalShowsRunning() throws {
        let path = try file([workflow("w1", run: "wf_393a8c45-852"), bash("b1")])
        let dir = (path as NSString).deletingPathExtension + "/subagents/workflows/wf_393a8c45-852"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingPathExtension) }
        let journal = dir + "/journal.jsonl"
        var lines = [line(["type": "launched"])]
        lines += (1...20).map { line(["type": "started", "agentId": "a\($0)", "label": "hunt"]) }
        lines += (1...11).map { line(["type": "result", "agentId": "a\($0)", "result": ["ok": true]]) }
        lines.append(line(["type": "error", "agentId": "a12", "error": "boom"]))
        try (lines.joined(separator: "\n") + "\n").write(toFile: journal, atomically: true, encoding: .utf8)

        var scan = BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: path)
        let before = launchTime.addingTimeInterval(-60)
        #expect(BackgroundTasks.counts(scan, processStartedAt: before) == (8, 1))

        // More agents finish: only the appended lines are read.
        let h = FileHandle(forWritingAtPath: journal)!
        h.seekToEndOfFile()
        h.write(Data(((13...19).map { line(["type": "result", "agentId": "a\($0)"]) }.joined(separator: "\n") + "\n").utf8))
        try h.close()
        BackgroundTasks.update(&scan, path: path)
        #expect(BackgroundTasks.counts(scan, processStartedAt: before) == (1, 1))

        // All through but the run itself not finished (between stages): still one.
        let h2 = FileHandle(forWritingAtPath: journal)!
        h2.seekToEndOfFile()
        h2.write(Data((line(["type": "result", "agentId": "a20"]) + "\n").utf8))
        try h2.close()
        BackgroundTasks.update(&scan, path: path)
        #expect(BackgroundTasks.counts(scan, processStartedAt: before) == (1, 1))

        // Its notice ends it and drops the journal.
        let t = FileHandle(forWritingAtPath: path)!
        t.seekToEndOfFile()
        t.write(Data((notice("w1") + "\n").utf8))
        try t.close()
        BackgroundTasks.update(&scan, path: path)
        #expect(BackgroundTasks.counts(scan, processStartedAt: before) == (0, 1))
        #expect(scan.journals.isEmpty && scan.workflowRuns.isEmpty)
    }

    /// A stopped run (the session moved to the cloud) gets no notice; its state file ends it.
    @Test func workflowWhoseStateFileSaysKilledIsOver() throws {
        let path = try file([workflow("w1", run: "wf_1")])
        let base = (path as NSString).deletingPathExtension
        let dir = base + "/subagents/workflows/wf_1"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: base + "/workflows", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let started = (1...9).map { line(["type": "started", "agentId": "a\($0)"]) }
        try (started.joined(separator: "\n") + "\n").write(toFile: dir + "/journal.jsonl", atomically: true, encoding: .utf8)
        var scan = BackgroundTasks.Scan()
        let before = launchTime.addingTimeInterval(-60)
        BackgroundTasks.update(&scan, path: path)
        #expect(BackgroundTasks.counts(scan, processStartedAt: before) == (9, 0))
        try #"{"runId":"wf_1","status":"killed","agentCount":9}"#.write(toFile: base + "/workflows/wf_1.json", atomically: true, encoding: .utf8)
        BackgroundTasks.update(&scan, path: path)
        #expect(BackgroundTasks.counts(scan, processStartedAt: before) == (0, 0))
        #expect(scan.finished.contains("w1"))
    }

    @Test func workflowRunIdThatLeavesItsFolderIsIgnored() throws {
        let path = try file([workflow("w1", run: "../../x")])
        var scan = BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: path)
        #expect(scan.journals.isEmpty)
        #expect(BackgroundTasks.counts(scan, processStartedAt: launchTime.addingTimeInterval(-60)) == (1, 0))
    }

    @Test func failedAndStoppedTasksCountAsFinished() throws {
        var scan = BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: try file([bash("b1"), agent("a1"), notice("b1", "failed"), notice("a1", "stopped")]))
        #expect(scan.running.isEmpty)
    }

    @Test func idsQuotedInPrintedTextAreIgnored() throws {
        var scan = BackgroundTasks.Scan()
        let printed = line(["type": "user", "toolUseResult": ["stdout": #"{"backgroundTaskId": "zzz"}"#]])
        let assistantText = line(["type": "assistant", "message": ["content": [["type": "text", "text": #""backgroundTaskId":"yyy""#]]]])
        BackgroundTasks.update(&scan, path: try file([printed, assistantText]))
        #expect(scan.running.isEmpty)
    }

    @Test func readsOnlyAppendedLinesAndWaitsForCompleteOnes() throws {
        let path = try file([bash("b1")])
        var scan = BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: path)
        #expect(scan.running.count == 1)
        let h = FileHandle(forWritingAtPath: path)!
        h.seekToEndOfFile()
        let half = notice("b1")
        h.write(Data(half.prefix(20).utf8))
        BackgroundTasks.update(&scan, path: path)
        #expect(scan.running.count == 1)
        h.write(Data((half.dropFirst(20) + "\n").utf8))
        try h.close()
        BackgroundTasks.update(&scan, path: path)
        #expect(scan.running.isEmpty)
    }

    @Test func noLiveProcessOrAnOlderLaunchMeansNotRunning() throws {
        var scan = BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: try file([bash("b1")]))
        #expect(BackgroundTasks.counts(scan, processStartedAt: nil) == (0, 0))
        // The process restarted after the launch: the task died with the old one.
        #expect(BackgroundTasks.counts(scan, processStartedAt: launchTime.addingTimeInterval(600)) == (0, 0))
    }

    @Test func findsALiveProcessBySessionId() throws {
        let id = UUID().uuidString.lowercased()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "sleep 30; true", "claude", "--output-format", "stream-json", "--resume=\(id)"]
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        Thread.sleep(forTimeInterval: 0.2)
        let start = try #require(SessionProcesses.startTimes(processName: "bash")[id])
        #expect(abs(start.timeIntervalSinceNow) < 10)
        #expect(SessionProcesses.startTimes()[id] == nil)  // not a process named claude
        p.terminate(); p.waitUntilExit()
        #expect(SessionProcesses.startTimes(processName: "bash")[id] == nil)
    }

    @Test func forkedSessionUsesItsOwnId() {
        let args = ProcessArguments(executablePath: "/x/claude", arguments: [
            "claude", "--resume=d4552e54-6ee0-4fa5-b9e1-2f2e43663767", "--fork-session",
            "--session-id=8ac6bba5-808e-4d31-8deb-7622fa148153"], environment: [])
        #expect(SessionProcesses.sessionId(in: args) == "8ac6bba5-808e-4d31-8deb-7622fa148153")
    }

    @Test func appStartedProcessIsFoundThroughItsHostSession() throws {
        // A process the Claude app started ahead of time: no id in its arguments, the app's
        // session id in its environment.
        let args = ProcessArguments(executablePath: "/x/claude", arguments: ["claude", "--await-claim"],
                                    environment: ["HOME=/x", "CLAUDE_CODE_HOST_SESSION_ID=local_19c6d36e-a3c3-4f2c-8d9d-38f0bc0073f7", "USER=y"])
        #expect(SessionProcesses.sessionId(in: args) == nil)
        #expect(SessionProcesses.hostSessionId(in: args) == "local_19c6d36e-a3c3-4f2c-8d9d-38f0bc0073f7")

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rec-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("org/account")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"cliSessionId":"3cadc0b9-ae23-4eb8-9e23-fa99989ce7e2","title":"x"}"#.utf8)
            .write(to: dir.appendingPathComponent("local_19c6d36e-a3c3-4f2c-8d9d-38f0bc0073f7.json"))
        #expect(ClaudeSessionIndex.cliSessionId(hostSessionId: "local_19c6d36e-a3c3-4f2c-8d9d-38f0bc0073f7", root: root)
                == "3cadc0b9-ae23-4eb8-9e23-fa99989ce7e2")
        #expect(ClaudeSessionIndex.cliSessionId(hostSessionId: "local_missing", root: root) == nil)
    }

    @Test func appStartedProcessesMapToTheirSession() {
        let old = Date(timeIntervalSince1970: 100), new = Date(timeIntervalSince1970: 200)
        let starts = ["cli-a": old, "local_x": new, "local_unknown": new, "cli-b": old]
        let map = SessionProcesses.bySession(starts) { $0 == "local_x" ? "cli-a" : nil }
        #expect(map == ["cli-a": new, "cli-b": old])
    }

    @Test func sessionIdFromArguments() {
        func args(_ a: [String]) -> ProcessArguments { ProcessArguments(executablePath: "/x", arguments: a, environment: []) }
        #expect(SessionProcesses.sessionId(in: args(["claude", "--resume=4D2676A3-D2EF-4FB1-9ACE-51C86BE6C14B"]))
                == "4d2676a3-d2ef-4fb1-9ace-51c86be6c14b")
        #expect(SessionProcesses.sessionId(in: args(["claude", "--session-id", "565b2962-feb9-4922-9a0b-faf4223f072d"]))
                == "565b2962-feb9-4922-9a0b-faf4223f072d")
        #expect(SessionProcesses.sessionId(in: args(["zsh", "-c", "--resume=not-a-uuid"])) == nil)
    }
}

@MainActor
struct BackgroundStoreTests {
    let store = SessionStore()
    let key = SessionKey(source: .claude, id: "s1")

    @Test func finishedTurnWithBackgroundWorkShowsWorking() throws {
        store.apply(try event("Stop"), now: t0)
        store.applyBackground(agents: 0, commands: 2, for: key, now: t0)
        #expect(store.sessions[0].state == .working)
        #expect(store.sessions[0].status == "2 tasks in background")
        store.applyBackground(agents: 0, commands: 1, for: key, now: t0)
        #expect(store.sessions[0].status == "1 task in background")
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        #expect(store.sessions[0].state == .done)
        #expect(store.sessions[0].status == "Done")
    }

    @Test func questionsAndPermissionsWin() throws {
        store.apply(try event("PermissionRequest", tool: "Bash", input: ["command": "x"]), now: t0)
        store.applyBackground(agents: 0, commands: 1, for: key, now: t0)
        #expect(store.sessions[0].state == .permission)
        store.apply(try event("Stop"), now: t0)
        store.applyBackground(agents: 0, commands: 1, for: key, now: t0)
        store.applyAppState(.init(title: nil, turnOpen: false, waitingFor: "Which one?"), for: key, now: t0)
        #expect(store.sessions[0].state == .question)
        store.applyBackground(agents: 0, commands: 1, for: key, now: t0)
        #expect(store.sessions[0].state == .question)
    }

    @Test func zeroOnAPlainDoneRowChangesNothing() throws {
        store.apply(try event("Stop"), now: t0)
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        #expect(store.sessions[0].status == "Done")
    }

    @Test func sessionEndClearsIt() throws {
        store.apply(try event("Stop"), now: t0)
        store.applyBackground(agents: 0, commands: 1, for: key, now: t0)
        store.apply(try event("SessionEnd"), now: t0)
        #expect(store.sessions[0].state == .ended)
        #expect(store.sessions[0].inBackground == nil)
    }
}
