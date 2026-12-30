import Darwin
import Foundation
import Testing
@testable import AgentGlanceCore

@MainActor
struct CodexRolloutsTests {
    let id = UUID().uuidString.lowercased()
    let store = SessionStore()
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func withRollout(_ body: (CodexRollouts.Writer, FileHandle) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("rollout-test-\(id).jsonl")
        let header = #"{"type":"session_meta","payload":{"id":"\#(id)","source":"vscode","thread_source":"user"}}"#
        try Data((header + "\n").utf8).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try body(.init(path: url.path, pid: getpid(), start: t0), file)
    }

    func line(_ type: String, _ seconds: Int, extra: String = "") -> Data {
        let timestamp = now.addingTimeInterval(Double(seconds)).ISO8601Format()
        let event = #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"\#(type)"\#(extra)}}"#
        return Data((event + "\n").utf8)
    }

    @Test func actualOpenFileDiscoveryIgnoresReadOnlyViewers() throws {
        try withRollout { writer, file in
            let url = URL(fileURLWithPath: writer.path)
            let reader = try FileHandle(forReadingFrom: url)
            defer { try? reader.close() }
            let root = url.deletingLastPathComponent()
            let paths = try #require(CodexRollouts.openPaths(pid: getpid(), root: root))
            #expect(paths.map { URL(fileURLWithPath: $0).lastPathComponent } == [url.lastPathComponent])
            try file.close()
            #expect(CodexRollouts.openPaths(pid: getpid(), root: root) == [])
        }
    }

    @Test func liveTurnWithoutHooksSurvivesPartialWritesAndStops() throws {
        try withRollout { writer, file in
            var reader = CodexRollouts()
            @MainActor func poll() {
                store.syncCodex(reader.scan(writers: [writer], inspected: [writer.pid]), now: now)
            }
            try file.write(contentsOf: line("task_started", 0) + line("item_completed", 1))
            poll()
            #expect(store.sessions.first?.state == .working)
            #expect(store.sessions.first?.transcriptPath == writer.path)
            #expect(store.sessions.first?.pid == writer.pid)
            let completion = line("task_complete", 2)
            try file.write(contentsOf: completion.dropLast(2))
            poll()
            #expect(store.sessions.first?.state == .working)
            try file.write(contentsOf: completion.suffix(2))
            poll()
            #expect(store.sessions.first?.status == "Done")
            try file.write(contentsOf: line("task_started", 3) + line("turn_aborted", 4))
            poll()
            #expect(store.sessions.first?.status == "Stopped")
            try file.write(contentsOf: line("task_complete", 5, extra: #","error":{"message":"You've hit your usage limit"}"#))
            poll()
            #expect(store.sessions.first?.halt == .usageLimit)
            try file.write(contentsOf: line("task_started", 6) + line("task_complete", 7))
            poll()
            #expect(store.sessions.first?.status == "Done")
            #expect(store.sessions.first?.halt == nil)
            try file.write(contentsOf: line("task_started", 8))
            poll()
            #expect(store.sessions.first?.state == .working)
            #expect(store.sessions.first?.halt == nil)
            #expect(store.sessions.count == 1)
        }
    }

    func item(_ seconds: Int, _ item: String) -> Data {
        line("item_completed", seconds, extra: #","item":"# + item)
    }
    func questionCall(_ seconds: Int, call: String) -> Data {
        let timestamp = now.addingTimeInterval(Double(seconds)).ISO8601Format()
        let entry = #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"function_call","name":"request_user_input_async","call_id":"\#(call)","encrypted_content":"gAAA"}}"#
        return Data((entry + "\n").utf8)
    }

    /// The Codex app runs no hooks: progress and questions come from its log alone.
    @Test func progressAndQuestionsFromTheLog() throws {
        try withRollout { writer, file in
            var reader = CodexRollouts()
            @MainActor func poll() { store.syncCodex(reader.scan(writers: [writer], inspected: [writer.pid]), now: now) }
            try file.write(contentsOf: line("task_started", 0)
                + item(1, #"{"type":"CommandExecution","parsed_cmd":[{"type":"read","name":"Gate.swift"}]}"#))
            poll()
            #expect(store.sessions.first?.status == "Reading Gate.swift")
            try file.write(contentsOf: item(2, #"{"type":"FileChange","changes":{"/x/a.swift":{},"/x/b.swift":{}}}"#))
            poll()
            #expect(store.sessions.first?.status == "Editing a.swift and 1 more")

            // Asked mid-turn: yellow at once, and still yellow when the turn ends.
            try file.write(contentsOf: questionCall(3, call: "call_q1")
                + item(3, #"{"type":"AgentMessage","id":"call_q1","content":[{"type":"Text","text":"Czech or English?"}]}"#)
                + item(4, #"{"type":"McpToolCall","appName":"Search Service"}"#))
            poll()
            #expect(store.sessions.first?.state == .question)
            #expect(store.sessions.first?.status == "Asking: Czech or English?")
            try file.write(contentsOf: line("task_complete", 5))
            poll()
            #expect(store.sessions.first?.state == .question)

            // Answered in a new turn: working, then done.
            try file.write(contentsOf: line("task_started", 6) + item(7, #"{"type":"UserMessage","content":[]}"#))
            poll()
            #expect(store.sessions.first?.state == .working)
            try file.write(contentsOf: line("task_complete", 8))
            poll()
            #expect(store.sessions.first?.status == "Done")

            // Answered mid-turn (an ordinary message is not a question).
            try file.write(contentsOf: line("task_started", 9) + questionCall(10, call: "call_q2")
                + item(10, #"{"type":"AgentMessage","id":"call_q2","content":[{"type":"Text","text":"Which PIN?"}]}"#))
            poll()
            #expect(store.sessions.first?.state == .question)
            try file.write(contentsOf: item(11, #"{"type":"UserMessage","content":[]}"#)
                + item(12, #"{"type":"AgentMessage","id":"msg_1","content":[{"type":"Text","text":"Thanks."}]}"#))
            poll()
            #expect(store.sessions.first?.state == .working)
            #expect(store.sessions.first?.status == "Thinking")

            // Asked and answered between two polls, then the turn ended: done, not yellow.
            try file.write(contentsOf: questionCall(13, call: "call_q3")
                + item(13, #"{"type":"AgentMessage","id":"call_q3","content":[{"type":"Text","text":"OK?"}]}"#))
            poll()
            #expect(store.sessions.first?.state == .question)
            try file.write(contentsOf: item(14, #"{"type":"UserMessage","content":[]}"#) + line("task_complete", 15))
            poll()
            #expect(store.sessions.first?.status == "Done")
        }
    }

    @Test func noHistoricalRowsOrSubagentsAndCanJoinLongTurn() throws {
        try withRollout { writer, file in
            var reader = CodexRollouts()
            try file.write(contentsOf: line("task_complete", -3600))
            store.syncCodex(reader.scan(writers: [writer], inspected: [writer.pid]), now: now)
            #expect(store.sessions.isEmpty)
            try file.write(contentsOf: line("task_started", -30) + Data(repeating: 65, count: 3 << 20) + Data([10]) + line("item_completed", 0))
            reader = CodexRollouts()
            store.syncCodex(reader.scan(writers: [writer], inspected: [writer.pid]), now: now)
            #expect(store.sessions.first?.state == .working)
            try file.truncate(atOffset: 0)
            try file.seek(toOffset: 0)
            let child = #"{"type":"session_meta","payload":{"id":"\#(id)","source":{"subagent":{}}}}"#
            try file.write(contentsOf: Data((child + "\n").utf8) + line("task_started", 1))
            reader = CodexRollouts()
            #expect(reader.scan(writers: [writer], inspected: [writer.pid]).activity.isEmpty)
        }
    }

    func snapshot(_ time: Date, _ state: TranscriptSignals.TurnState = .unknown, second: Bool = false) -> CodexRollouts.Snapshot {
        let ids = second ? [id, "other"] : [id]
        let rows = ids.map { key in
            CodexRollouts.Activity(id: key, writer: .init(path: "/tmp/\(key).jsonl", pid: 55, start: t0),
                                   date: time, state: state, startedAt: state == .unknown ? time : nil)
        }
        return .init(activity: rows, openPaths: Set(rows.map(\.writer.path)), inspected: [55])
    }

    @Test func sharedServerThreadCloseRequiresTwoSuccessfulScans() throws {
        store.syncCodex(snapshot(now, .ended, second: true), now: now)
        let restored = SessionStore()
        restored.restore(try JSONDecoder().decode(Persistence.Snapshot.self, from: JSONEncoder().encode(store.snapshot)))
        restored.syncCodex(.init(activity: [], openPaths: [], inspected: []), now: now)
        restored.syncCodex(snapshot(now, .ended), now: now)
        #expect(restored.sessions.map(\.state) == [.done, .done])
        restored.syncCodex(snapshot(now, .ended), now: now + 2)
        restored.syncCodex(snapshot(now, .ended, second: true), now: now + 4)
        #expect(restored.sessions.map(\.state) == [.done, .ended])
        restored.syncCodex(snapshot(now + 5, second: true), now: now + 6)
        #expect(restored.sessions.map(\.state) == [.working, .working])
    }

    @Test func dismissPersistsUntilNewActivity() throws {
        let time = Date()
        store.syncCodex(snapshot(time), now: time)
        store.dismiss(.init(source: .codex, id: id))
        let restored = SessionStore()
        restored.restore(try JSONDecoder().decode(Persistence.Snapshot.self, from: JSONEncoder().encode(store.snapshot)))
        restored.syncCodex(snapshot(time), now: time + 2)
        #expect(restored.sessions.isEmpty)
        restored.syncCodex(snapshot(time + 10), now: time + 10)
        #expect(restored.sessions.count == 1)
    }

    @Test func staleLogDoesNotReplaceHookPermissionOrReviveClosedThread() throws {
        store.apply(try event("PermissionRequest", source: .codex, session: id, tool: "Bash", pid: 55), now: now)
        store.syncCodex(snapshot(now - 1), now: now)
        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.state == .permission)
        var progress = snapshot(now + 1).activity[0]
        progress.startedAt = nil
        store.syncCodex(.init(activity: [progress], openPaths: [progress.writer.path], inspected: [55]), now: now + 1)
        #expect(store.sessions.first?.state == .permission)
        store.apply(try event("SessionEnd", source: .codex, session: id, pid: 55), now: now + 2)
        store.syncCodex(snapshot(now + 1), now: now + 3)
        #expect(store.sessions.first?.state == .ended)
        #expect(store.sessions.first?.pid == nil)
    }

    @Test func resumedThreadBindsToNewProcessBeforeCheckingOldPID() throws {
        store.apply(try event("UserPromptSubmit", source: .codex, session: id, pid: 44), now: now)
        store.syncCodex(snapshot(now + 1), now: now + 2)
        store.reconcileProcesses(now: now + 2, source: .codex) { $0 == 55 ? t0 : nil }
        #expect(store.sessions.first?.pid == 55)
        #expect(store.sessions.first?.state == .working)
        store.reconcileProcesses(now: now + 3, source: .codex) { _ in nil }
        #expect(store.sessions.first?.state == .ended)
    }

    @Test func menuReportsLocalTrackingWithoutInventingHookTraffic() {
        #expect(SourceHealth.subtitle(source: .codex, enabled: true, hooksCurrent: true, lastEventAt: nil,
                                      followingCodexLogs: true) == "Following local session logs")
    }
}
