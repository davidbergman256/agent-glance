import Foundation
import Testing
@testable import AgentGlanceCore

struct AppStateRecordTests {
    let now = Date(timeIntervalSince1970: 1_796_974_700)
    var nowMs: Double { now.timeIntervalSince1970 * 1000 }

    @Test func closingQuestionIsWaiting() {
        let s = ClaudeSessionIndex.appState(record: ["title": "T", "turnOpenAt": NSNull(), "standingAsk": ["at": nowMs - 5000]], now: now)
        #expect(s.waitingFor == "")
        #expect(!s.turnOpen)
        #expect(s.title == "T")
    }

    @Test func blockedSummaryGivesItsText() {
        let s = ClaudeSessionIndex.appState(record: [
            "lastAssistantUuid": "u2", "postTurnSummaryFor": "u2",
            "postTurnSummary": ["status_category": "blocked", "needs_action": "Type your password in the terminal"],
        ], now: now)
        #expect(s.waitingFor == "Type your password in the terminal")
    }

    @Test func summaryOfAnOlderMessageIsIgnored() {
        let s = ClaudeSessionIndex.appState(record: [
            "lastAssistantUuid": "u3", "postTurnSummaryFor": "u2",
            "postTurnSummary": ["status_category": "blocked", "needs_action": "old"],
        ], now: now)
        #expect(s.waitingFor == nil)
    }

    @Test func completedSummaryAndExpiredAskAreNotWaiting() {
        let s = ClaudeSessionIndex.appState(record: [
            "postTurnSummary": ["status_category": "completed", "needs_action": ""],
            "standingAsk": ["at": nowMs - 8 * 24 * 3600 * 1000],
        ], now: now)
        #expect(s.waitingFor == nil)
    }

    /// The question a reply ends on, which the app draws answer buttons for.
    @Test func answerBoxQuestionIsWaiting() {
        let box: [String: Any] = ["afterUuid": "u2", "recap": "Pushed 2aa11e9.",
                                  "ask": "Rebuild and reinstall the app?",
                                  "actions": [["label": "Yes, reinstall"], ["label": "Not now"]]]
        let current = ClaudeSessionIndex.appState(record: ["lastAssistantUuid": "u2", "turnOpenAt": NSNull(), "answerBox": box], now: now)
        #expect(current.waitingFor == "Rebuild and reinstall the app?")
        // Answered: a newer reply makes the box stale.
        #expect(ClaudeSessionIndex.appState(record: ["lastAssistantUuid": "u3", "answerBox": box], now: now).waitingFor == nil)
        // A box with no question (a recap only) isn't waiting.
        let recapOnly: [String: Any] = ["afterUuid": "u2", "recap": "Done.", "ask": "  "]
        #expect(ClaudeSessionIndex.appState(record: ["lastAssistantUuid": "u2", "answerBox": recapOnly], now: now).waitingFor == nil)
        #expect(ClaudeSessionIndex.appState(record: ["lastAssistantUuid": "u2", "answerBox": NSNull()], now: now).waitingFor == nil)
        #expect(ClaudeSessionIndex.appState(record: ["isArchived": true, "lastAssistantUuid": "u2", "answerBox": box], now: now).waitingFor == nil)
    }

    @Test func runningTurnAndArchivedSessions() {
        #expect(ClaudeSessionIndex.appState(record: ["turnOpenAt": nowMs], now: now).turnOpen)
        #expect(ClaudeSessionIndex.appState(record: ["isArchived": true, "standingAsk": ["at": nowMs]], now: now).waitingFor == nil)
    }
}

@MainActor
struct AppStateStoreTests {
    let store = SessionStore()
    let key = SessionKey(source: .claude, id: "s1")
    func app(_ waiting: String?, open: Bool = false) -> ClaudeSessionIndex.AppState {
        .init(title: nil, turnOpen: open, waitingFor: waiting)
    }

    @Test func finishedTurnThatAsksTurnsYellow() throws {
        store.apply(try event("UserPromptSubmit"), now: t0)
        store.apply(try event("Stop"), now: t0)
        store.applyAppState(app("Which is it?"), for: key, now: t0)
        #expect(store.sessions[0].state == .question)
        #expect(store.sessions[0].status == "Which is it?")
        store.applyAppState(app(""), for: key, now: t0)
        #expect(store.sessions[0].status == "Waiting for your answer")
    }

    @Test func answeringTurnsItBackToWorking() throws {
        store.apply(try event("Stop"), now: t0)
        store.applyAppState(app("Which is it?"), for: key, now: t0)
        store.apply(try event("UserPromptSubmit"), now: t0)
        #expect(store.sessions[0].state == .working)
        #expect(store.sessions[0].waitingPerApp == nil)
    }

    @Test func clearedAskTurnsGreenAgain() throws {
        store.apply(try event("Stop"), now: t0)
        store.applyAppState(app("Which is it?"), for: key, now: t0)
        store.applyAppState(app(nil), for: key, now: t0)
        #expect(store.sessions[0].state == .done)
        #expect(store.sessions[0].status == "Done")
    }

    @Test func neverOverridesAWorkingOrRedRow() throws {
        store.apply(try event("UserPromptSubmit"), now: t0)
        store.applyAppState(app("stale"), for: key, now: t0)
        #expect(store.sessions[0].state == .working)
        store.apply(try event("PermissionRequest", tool: "Bash", input: ["command": "x"]), now: t0)
        store.applyAppState(app("stale"), for: key, now: t0)
        #expect(store.sessions[0].state == .permission)
        store.applyAppState(app(nil), for: key, now: t0)
        #expect(store.sessions[0].state == .permission)
    }

    @Test func runningTurnIsLeftToHooks() throws {
        store.apply(try event("Stop"), now: t0)
        store.applyAppState(app("x", open: true), for: key, now: t0)
        #expect(store.sessions[0].state == .done)
    }

    @Test func oldSnapshotsWithoutTheNewFieldStillLoad() throws {
        let old = #"{"key":{"source":"claude","id":"a"},"title":"T","state":"done","status":"Done","updatedAt":0,"awaitingAnswer":false,"titleIsFinal":true}"#
        let s = try JSONDecoder().decode(Session.self, from: Data(old.utf8))
        #expect(s.waitingPerApp == nil)
    }
}
