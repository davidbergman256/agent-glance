import Foundation
import Testing
@testable import AgentGlanceCore

struct HaltSignalTests {
    func line(_ obj: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }
    func tail(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }

    @Test func codexUsageLimitStop() {
        let t = tail([
            line(["type": "event_msg", "payload": ["type": "task_started"]]),
            line(["type": "event_msg", "payload": ["type": "token_count"]]),
            line(["type": "event_msg", "payload": ["type": "task_complete", "last_agent_message": NSNull(),
                                                  "error": ["message": "You\u{2019}ve hit your usage limit. Upgrade to Pro"]]]),
        ])
        #expect(TranscriptSignals.turnState(tail: t) == .usageLimit("You\u{2019}ve hit your usage limit. Upgrade to Pro"))
    }

    @Test func codexNormalEndErrorAndAbort() {
        #expect(TranscriptSignals.turnState(tail: tail([line(["type": "event_msg", "payload": ["type": "task_complete"]])])) == .ended)
        #expect(TranscriptSignals.turnState(tail: tail([
            line(["type": "event_msg", "payload": ["type": "task_complete", "error": ["message": "stream disconnected"]]]),
        ])) == .failed("stream disconnected"))
        #expect(TranscriptSignals.turnState(tail: tail([line(["type": "event_msg", "payload": ["type": "turn_aborted"]])])) == .interrupted)
        // A new turn after a failed one: unsettled.
        #expect(TranscriptSignals.turnState(tail: tail([
            line(["type": "event_msg", "payload": ["type": "task_complete", "error": ["message": "You've hit your usage limit."]]]),
            line(["type": "event_msg", "payload": ["type": "task_started"]]),
        ])) == .unknown)
    }

    @Test func claudeFiveHourLimitEntry() {
        let t = tail([
            line(["type": "user", "message": ["content": "go on"]]),
            line(["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit", "apiErrorStatus": 429,
                  "message": ["model": "<synthetic>", "stop_reason": "stop_sequence",
                              "content": [["type": "text", "text": "You've hit your 5-hour limit · resets 12:10pm (Europe/London)"]]]]),
        ])
        #expect(TranscriptSignals.turnState(tail: t) == .usageLimit("You've hit your 5-hour limit · resets 12:10pm (Europe/London)"))
    }
}

@MainActor
struct HaltStoreTests {
    let store = SessionStore()
    let key = SessionKey(source: .codex, id: "c1")

    @Test func haltedUntilTheNextEvent() throws {
        store.apply(try event("UserPromptSubmit", source: .codex, session: "c1", prompt: "go"), now: t0)
        store.markHalted(key, .usageLimit, message: "You've hit your usage limit.", now: t0)
        #expect(store.sessions[0].state == .done)
        #expect(store.sessions[0].halt == .usageLimit)
        #expect(store.sessions[0].status == "Hit usage limit")
        #expect(store.sessions[0].detail == "You've hit your usage limit.")
        store.apply(try event("UserPromptSubmit", source: .codex, session: "c1", prompt: "again"), now: t0)
        #expect(store.sessions[0].halt == nil)
        #expect(store.sessions[0].state == .working)
    }

    @Test func redAndYellowRowsAreNotHalted() throws {
        store.apply(try event("PermissionRequest", source: .codex, session: "c1", tool: "shell", input: ["command": "x"]), now: t0)
        store.markHalted(key, .error, message: nil, now: t0)
        #expect(store.sessions[0].state == .permission)
        #expect(store.sessions[0].halt == nil)
    }

    @Test func backgroundCountsAndAppQuestionsCannotEraseAFailure() throws {
        let claude = SessionKey(source: .claude, id: "h1")
        store.apply(try event("UserPromptSubmit", session: "h1", prompt: "go"), now: t0)
        store.markHalted(claude, .error, message: "boom", now: t0)
        #expect(store.sessions[0].isHalted)
        store.applyBackground(agents: 1, commands: 0, for: claude, now: t0)
        #expect(store.sessions[0].runningAgents == 1)
        #expect(store.sessions[0].halt == .error && store.sessions[0].isHalted)

        store.applyBackground(agents: 0, commands: 0, for: claude, now: t0)
        #expect(store.sessions[0].halt == .error)
        store.markHalted(claude, .usageLimit, message: nil, now: t0)
        store.applyAppState(.init(title: nil, turnOpen: false, waitingFor: "Pick one"), for: claude, now: t0)
        #expect(store.sessions[0].state == .done)
        #expect(store.sessions[0].halt == .usageLimit)
    }

    @Test func everyEndOfTurnClearsEverythingPending() throws {
        store.apply(try event("UserPromptSubmit", source: .codex, session: "c1", prompt: "go"), now: t0)
        store.apply(try event("PreToolUse", source: .codex, session: "c1", tool: "Agent"), now: t0)
        #expect(store.sessions[0].foregroundAgents == 1)
        store.markInterrupted(key, now: t0)
        let s = store.sessions[0]
        #expect(s.state == .done && s.status == "Stopped")
        #expect(s.foregroundAgents == nil && s.inBackground == nil && s.detail == nil && !s.awaitingAnswer)
    }

    @Test func savesOnlyWhenSomethingChanged() throws {
        var saves = 0
        store.didChange = { saves += 1 }
        store.apply(try event("UserPromptSubmit", source: .codex, session: "c1", prompt: "go"), now: t0)
        #expect(saves == 1)
        store.markTurnEnded(key, now: t0)
        #expect(saves == 2)
        // Repeats of what the row already shows change nothing, so nothing is written.
        store.markTurnEnded(key, now: t0)
        store.markInterrupted(key, now: t0)
        store.applyBackground(agents: 0, commands: 0, for: key, now: t0)
        store.setTitle(store.sessions[0].title, for: key, final: false)
        store.apply(try event("Notification", source: .codex, session: "c1"), now: t0)
        #expect(saves == 2)
    }
}

struct TurnStateFilterTests {
    @Test func bigRecordsAfterTheAnswerAreSkipped() {
        let answer = #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"hi"}]}}"#
        let record = #"{"type":"system","subtype":"turn_duration","blob":""# + String(repeating: "x", count: 100_000) + #""}"#
        #expect(TranscriptSignals.turnState(tail: Data([answer, record, record].joined(separator: "\n").utf8)) == .ended)
    }
}
