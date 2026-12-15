import Foundation
import Testing
@testable import AgentGlanceCore

@MainActor
struct SubagentTests {
    let store = SessionStore()
    let key = SessionKey(source: .claude, id: "s1")
    var row: Session { store.sessions[0] }

    @Test func foregroundSubagentsShowAsACountNotTheirTools() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        for _ in 0..<3 { store.apply(try event("PreToolUse", tool: "Agent"), now: t0) }
        #expect(row.status == "3 subagents")
        // A subagent's own tool call arrives on the same session.
        store.apply(try event("PreToolUse", tool: "WebFetch"), now: t0)
        #expect(row.status == "3 subagents")
        store.apply(try event("PostToolUse", tool: "Agent"), now: t0)
        store.apply(try event("PostToolUse", tool: "WebFetch"), now: t0)
        #expect(row.status == "2 subagents")
        store.apply(try event("PostToolUse", tool: "Agent"), now: t0)
        store.apply(try event("PostToolUse", tool: "Agent"), now: t0)
        store.apply(try event("PreToolUse", tool: "Bash"), now: t0)
        #expect(row.status == "Running command")
        #expect(row.foregroundAgents == nil)
    }

    @Test func asyncSubagentsDuringAndAfterTheTurn() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.apply(try event("PreToolUse", tool: "WebSearch"), now: t0)
        store.applyBackground(agents: 5, commands: 0, for: key, now: t0)
        #expect(row.status == "5 subagents")
        store.apply(try event("PreToolUse", tool: "WebFetch"), now: t0)
        #expect(row.status == "5 subagents")
        // The turn ends while they run: stays working, no green flash.
        store.apply(try event("Stop"), now: t0)
        #expect(row.state == .working)
        #expect(row.status == "5 subagents")
        store.applyBackground(agents: 2, commands: 1, for: key, now: t0)
        #expect(row.status == "2 subagents · 1 task")
        store.applyBackground(agents: 0, commands: 1, for: key, now: t0)
        #expect(row.status == "1 task in background")
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        #expect(row.state == .done)
        #expect(row.status == "Done")
    }

    @Test func subagentToolCallsAfterTheTurnDontFlipItToDone() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.applyBackground(agents: 2, commands: 0, for: key, now: t0)
        // The transcript shows the main turn ended (no Stop hook reached the app).
        store.markTurnEnded(key, now: t0)
        #expect(row.state == .working)
        #expect(row.inBackground == true)
        #expect(row.status == "2 subagents")
        // A subagent's tool call: still background work, so the turn check leaves it alone.
        store.apply(try event("PreToolUse", tool: "WebSearch"), now: t0)
        #expect(row.inBackground == true)
        #expect(row.status == "2 subagents")
        store.markTurnEnded(key, now: t0)
        #expect(row.state == .working)
        // A new prompt is a real turn again.
        store.apply(try event("UserPromptSubmit", prompt: "more"), now: t0)
        #expect(row.inBackground == nil)
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        store.markTurnEnded(key, now: t0)
        #expect(row.state == .done)
    }

    /// Ultracode: a Workflow's subagents report under the parent session id and keep calling
    /// tools after the parent's turn ended.
    @Test func workflowSubagentToolCallsDontReopenAFinishedRow() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.apply(try event("Stop"), now: t0)
        #expect(row.state == .done)
        store.apply(try event("PreToolUse", tool: "Read", agentId: "a1"), now: t0)
        store.apply(try event("PostToolUse", tool: "Read", agentId: "a1"), now: t0)
        #expect(row.state == .done)
        #expect(row.status == "Done")
        // The sweep finds the running Workflow: background work until its notice.
        store.applyBackground(agents: 1, commands: 0, for: key, now: t0)
        #expect(row.state == .working)
        #expect(row.inBackground == true)
        store.apply(try event("PostToolUse", tool: "Grep", agentId: "a2"), now: t0)
        #expect(row.status == "1 subagent")
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        #expect(row.state == .done)
    }

    @Test func workflowLaunchedDuringTheTurnKeepsTheRowInBackground() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.apply(try event("PostToolUse", tool: "Workflow"), now: t0)
        store.applyBackground(agents: 1, commands: 0, for: key, now: t0)
        store.apply(try event("Stop"), now: t0)
        #expect(row.state == .working)
        #expect(row.status == "1 subagent")
        store.apply(try event("PostToolUse", tool: "Bash", agentId: "a1"), now: t0)
        #expect(row.status == "1 subagent")
        #expect(row.inBackground == true)
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        #expect(row.state == .done)
    }

    @Test func countDroppingToZeroMidTurnGoesBackToThinking() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.applyBackground(agents: 1, commands: 0, for: key, now: t0)
        #expect(row.status == "1 subagent")
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        #expect(row.status == "Thinking")
        #expect(row.state == .working)
    }

    @Test func aSubagentsPermissionPromptStillTurnsRed() throws {
        store.apply(try event("UserPromptSubmit", prompt: "go"), now: t0)
        store.apply(try event("PreToolUse", tool: "Agent"), now: t0)
        store.apply(try event("PermissionRequest", tool: "Bash", input: ["command": "rm -rf build", "description": "Clean"]), now: t0)
        #expect(row.state == .permission)
        #expect(row.detail == "Bash: rm -rf build\nClean")
        store.apply(try event("PostToolUse", tool: "Bash", input: ["command": "rm -rf build"]), now: t0)
        #expect(row.status == "1 subagent")
        #expect(row.detail == nil)
    }

    @Test func questionDetailListsTheChoices() throws {
        store.apply(try event("PreToolUse", tool: "AskUserQuestion", input: [
            "questions": [["question": "Which DB?", "options": [["label": "Postgres"], ["label": "SQLite"]]]],
        ]), now: t0)
        #expect(row.detail == "Which DB?\n· Postgres\n· SQLite")
    }

    @Test func jumpOrderOldestWaitingFirstThenCycles() throws {
        store.apply(try event("Stop", session: "done"), now: t0)
        store.apply(try event("PermissionRequest", session: "b", tool: "Bash", input: ["command": "x"]), now: t0 + 20)
        store.apply(try event("PreToolUse", session: "a", tool: "AskUserQuestion", input: ["questions": [["question": "?"]]]), now: t0 + 10)
        let a = SessionKey(source: .claude, id: "a"), b = SessionKey(source: .claude, id: "b")
        #expect(store.nextAttention(after: nil)?.key == a)
        #expect(store.nextAttention(after: a)?.key == b)
        #expect(store.nextAttention(after: b)?.key == a)
        store.apply(try event("Stop", session: "a"), now: t0 + 30)
        store.apply(try event("Stop", session: "b"), now: t0 + 40)
        #expect(store.nextAttention(after: nil)?.key == b)  // nothing waiting: latest finished
    }
}

struct TranscriptPreviewTests {
    func line(_ obj: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }

    @Test func claudeLastAssistantTextSkipsToolCalls() {
        let tail = [
            line(["type": "assistant", "message": ["content": [["type": "text", "text": "## Plan\n\n\nFirst answer"]]]]),
            line(["type": "assistant", "message": ["content": [["type": "tool_use", "name": "Bash", "input": [:]]]]]),
            line(["type": "user", "message": ["content": "ok"]]),
        ].joined(separator: "\n")
        #expect(TranscriptPreview.lastAssistantText(tail: Data(tail.utf8)) == "Plan\n\nFirst answer")
    }

    @Test func codexAgentMessage() {
        let tail = [
            line(["type": "response_item", "payload": ["type": "message", "role": "assistant",
                                                      "content": [["type": "output_text", "text": "older"]]]]),
            line(["type": "event_msg", "payload": ["type": "agent_message", "message": "Pushed the fix."]]),
        ].joined(separator: "\n")
        #expect(TranscriptPreview.lastAssistantText(tail: Data(tail.utf8)) == "Pushed the fix.")
    }

    @Test func longTextIsClipped() {
        let tail = line(["type": "assistant", "message": ["content": [["type": "text", "text": String(repeating: "a", count: 2000)]]]])
        let text = TranscriptPreview.lastAssistantText(tail: Data(tail.utf8))
        #expect(text?.count == TranscriptPreview.limit)
        #expect(text?.hasSuffix("…") == true)
    }

    @Test func directiveLinesAreSkipped() {
        #expect(TranscriptPreview.clean("::browser-complete{title=\"x\"}\nAll set.") == "All set.")
        #expect(TranscriptPreview.clean("std::move{ }") == "std::move{ }")
    }
}
