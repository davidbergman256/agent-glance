import Foundation
import Testing
@testable import AgentGlanceCore

/// The fixes from the robustness review: each test is one way a row used to end up wrong.
@MainActor
struct HardeningStoreTests {
    let store = SessionStore()
    let key = SessionKey(source: .claude, id: "s1")
    var row: Session { store.sessions[0] }

    @Test func aSubagentsPermissionStaysRedWhileOthersWork() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.apply(try event("PreToolUse", tool: "Agent"), now: t0)
        store.apply(try event("PreToolUse", tool: "Agent"), now: t0)
        store.apply(try event("PermissionRequest", tool: "WebFetch", input: ["url": "https://a.example"]), now: t0)
        // Claude Code follows the request with a notice about the same prompt.
        store.apply(try event("Notification", notificationType: "permission_prompt", message: "Claude needs your permission"), now: t0)
        #expect(row.state == .permission)
        // The other subagent keeps calling tools: still red.
        store.apply(try event("PreToolUse", tool: "Grep", input: ["pattern": "x"]), now: t0)
        store.apply(try event("PostToolUse", tool: "Grep", input: ["pattern": "x"]), now: t0)
        #expect(row.state == .permission)
        // Approved: the requested call itself runs.
        store.apply(try event("PostToolUse", tool: "WebFetch", input: ["url": "https://a.example"]), now: t0)
        #expect(row.state == .working)
        #expect(row.permissionFor == nil)
    }

    @Test func withoutSubagentsAnyToolCallMeansItWasAnswered() throws {
        store.apply(try event("PermissionRequest", tool: "Bash", input: ["command": "ls"]), now: t0)
        store.apply(try event("PreToolUse", tool: "Read", input: ["file_path": "/x"]), now: t0)
        #expect(row.state == .working)
    }

    @Test func aStaleInterruptDoesNotStopTheNextTurn() throws {
        let escAt = t0.addingTimeInterval(10)
        store.apply(try event("UserPromptSubmit", prompt: "new"), now: escAt.addingTimeInterval(5))
        store.markInterrupted(key, writtenAt: escAt, now: escAt.addingTimeInterval(6))
        #expect(row.state == .working)
        // One written during this turn does stop it.
        store.markInterrupted(key, writtenAt: escAt.addingTimeInterval(7), now: escAt.addingTimeInterval(8))
        #expect(row.state == .done && row.status == "Stopped")
    }

    @Test func backToBackgroundWorkAfterAPermission() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.applyBackground(agents: 1, commands: 0, for: key, now: t0)
        store.apply(try event("Stop"), now: t0)
        #expect(row.inBackground == true)
        store.apply(try event("PermissionRequest", tool: "Bash", input: ["command": "rm x"]), now: t0)
        #expect(row.state == .permission)
        store.applyBackground(agents: 1, commands: 0, for: key, now: t0)
        #expect(row.state == .permission)  // background counts never turn a red row blue
        store.apply(try event("PostToolUse", tool: "Bash", input: ["command": "rm x"]), now: t0)
        #expect(row.state == .working && row.inBackground == true)
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        #expect(row.state == .done)  // not stuck blue once the subagent finishes
    }

    @Test func codexAsyncQuestionIsYellowAgainWhenTheTurnEnds() throws {
        let codex = SessionKey(source: .codex, id: "c1")
        store.apply(try event("UserPromptSubmit", source: .codex, session: "c1", prompt: "go"), now: t0)
        store.apply(try event("PreToolUse", source: .codex, session: "c1", tool: "request_user_input_async",
                              input: ["questions": [["question": "Which DB?"]]]), now: t0)
        #expect(row.state == .question)
        store.apply(try event("PreToolUse", source: .codex, session: "c1", tool: "shell", input: ["command": "ls"]), now: t0)
        #expect(row.state == .working)
        store.apply(try event("Stop", source: .codex, session: "c1"), now: t0)
        #expect(row.state == .question && row.status == "Asking: Which DB?")
        store.apply(try event("UserPromptSubmit", source: .codex, session: "c1", prompt: "postgres"), now: t0)
        #expect(row.state == .working && row.pendingAsk == nil)
        _ = codex
    }

    @Test func aFailedToolCallCountsAsFinished() throws {
        store.apply(try event("PreToolUse", tool: "Agent"), now: t0)
        #expect(row.foregroundAgents == 1)
        store.apply(try event("PostToolUseFailure", tool: "Agent"), now: t0)
        #expect(row.foregroundAgents == nil && row.state == .working && row.status == "Thinking")
    }

    @Test func theProcessEndingEndsTheRow() throws {
        store.apply(try event("PermissionRequest", tool: "Bash", input: ["command": "ls"], pid: 4242), now: t0)
        #expect(row.pid == 4242)
        store.processEnded(key, now: t0)
        #expect(row.state == .ended && row.status == "Ended" && row.pid == nil)
    }
}

struct HardeningFileTests {
    func temp(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ag-\(UUID().uuidString)-\(name)")
    }

    @Test func oneOddRowDoesNotCostTheOthers() throws {
        let url = temp("sessions.json")
        defer { try? FileManager.default.removeItem(at: url) }
        let json = """
        {"bootTime": 5, "dismissedCloud": {}, "sessions": [
          {"key": {"source": "claude", "id": "a"}, "title": "Fine", "state": "working", "status": "Thinking", "updatedAt": 1},
          {"key": {"source": "claude", "id": "b"}, "title": "Future", "state": "someNewState", "updatedAt": 1},
          {"key": {"source": "nowhere", "id": "c"}, "title": "Bad source"},
          {"title": "No key"}
        ]}
        """
        try Data(json.utf8).write(to: url)
        let snap = try #require(Persistence.load(from: url, bootTime: 5))
        #expect(snap.sessions.map(\.key.id) == ["a", "b"])
        #expect(snap.sessions[1].state == .done && snap.sessions[1].status == "")
        #expect(!snap.sessions[0].awaitingAnswer)
    }

    @Test func anUnreadableFileIsKeptAside() throws {
        let url = temp("sessions.json")
        let aside = url.deletingPathExtension().appendingPathExtension("unreadable.json")
        defer { try? FileManager.default.removeItem(at: aside) }
        try Data("not json".utf8).write(to: url)
        #expect(Persistence.load(from: url, bootTime: 5) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: aside.path))
    }

    @Test func newFieldsSurviveSaving() throws {
        let url = temp("sessions.json")
        defer { try? FileManager.default.removeItem(at: url) }
        var s = Session(key: SessionKey(source: .codex, id: "x"), title: "T", state: .question, status: "Asking", updatedAt: t0)
        s.pendingAsk = Ask(status: "Asking", detail: "Which?")
        s.pid = 77
        s.pidStartedAt = t0
        Persistence.save(Persistence.Snapshot(bootTime: 5, sessions: [s], dismissedCloud: [:]), to: url)
        #expect(Persistence.load(from: url, bootTime: 5)?.sessions == [s])
    }

    @Test func hookPidIsRead() throws {
        #expect(try event("Stop", pid: 999).pid == 999)
        #expect(try event("Stop", pid: 1).pid == nil)  // launchd: not an agent
        #expect(try event("Stop").pid == nil)
    }

    @Test func oneInstanceAtATime() {
        let url = temp("instance.lock")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(SingleInstance.claim(url))
        #expect(!SingleInstance.claim(url))
    }

    @Test func interruptionCarriesItsTime() {
        let line = #"{"type":"user","timestamp":"2026-12-13T10:00:00.000Z","message":{"content":"[Request interrupted by user]"}}"#
        let hit = TranscriptSignals.interruption(tail: Data(line.utf8))
        #expect(hit?.date == ISODate.parse("2026-12-13T10:00:00.000Z"))
        #expect(TranscriptSignals.interruption(tail: Data(#"{"type":"assistant","message":{"stop_reason":"end_turn"}}"#.utf8)) == nil)
    }

    @Test func hugeTranscriptsAreReadFromNearTheEndInPieces() throws {
        let url = temp("t.jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        func launch(_ id: String) -> String {
            #"{"type":"user","timestamp":"2026-12-13T10:00:00Z","toolUseResult":{"backgroundTaskId":"\#(id)"}}"#
        }
        let filler = #"{"type":"assistant","blob":""# + String(repeating: "x", count: 3000) + #""}"#
        let lines = [launch("early")] + Array(repeating: filler, count: 20) + [launch("late"), filler]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        var scan = BackgroundTasks.Scan()
        // Read only the last 10 KB, in 1 KB pieces (shorter than one filler line).
        BackgroundTasks.update(&scan, path: url.path, firstReadLimit: 10_000, chunk: 1024)
        #expect(Set(scan.running.keys) == ["late"])
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! UInt64
        #expect(scan.offset == size)
    }
}

/// The watcher runs its handlers on a background queue: this exercises both (an event and a
/// cancel) so a closure that wrongly inherits the main actor traps here, not in the app.
@MainActor
struct TranscriptWatcherTests {
    @Test func reportsAnInterruptFromItsQueueAndCancelsCleanly() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ag-watch-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{}\n".utf8).write(to: url)
        let key = SessionKey(source: .claude, id: "w1")
        var s = Session(key: key, title: "W", state: .working, status: "Thinking", updatedAt: t0)
        s.transcriptPath = url.path
        let watchers = TranscriptWatchers()
        let got = Box()
        watchers.sync([s]) { k, _ in got.key = k }
        #expect(watchers.watchedKeys == [key])
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"user","message":{"content":"[Request interrupted by user]"}}"#.utf8 + [0x0A]))
        try handle.close()
        for _ in 0..<50 where got.key == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(got.key == key)
        s.state = .done
        watchers.sync([s]) { _, _ in }
        #expect(watchers.watchedKeys.isEmpty)
        try await Task.sleep(for: .milliseconds(100))  // let the cancel handler run on its queue
    }

    @MainActor final class Box { var key: SessionKey? }
}
