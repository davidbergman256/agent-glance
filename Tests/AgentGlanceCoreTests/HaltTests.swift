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
}
