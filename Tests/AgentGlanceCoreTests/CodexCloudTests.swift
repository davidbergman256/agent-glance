import Foundation
import Testing
@testable import AgentGlanceCore

/// The answer's shape was recorded from the live service on 2026-12-30.
@MainActor
struct CodexCloudTests {
    let store = SessionStore()
    let now = Date(timeIntervalSince1970: 1_798_661_485)

    func thread(_ id: String, _ status: [String: Any], name: String? = "Task", at offset: TimeInterval = 0,
                originator: String = "codex_cloud") -> [String: Any] {
        var t: [String: Any] = ["id": id, "status": status, "originator": originator, "preview": "",
                                "createdAt": "1798658559", "updatedAt": "\(Int(now.timeIntervalSince1970 + offset))"]
        if let name { t["name"] = name }
        return t
    }
    func active(_ flags: String...) -> [String: Any] {
        ["active": ["activeFlags": flags.isEmpty ? [:] : ["values": flags]]]
    }
    func parse(_ threads: [[String: Any]]) throws -> [CloudSession] {
        try #require(CodexCloud.parse(try JSONSerialization.data(withJSONObject: ["data": ["values": threads]])))
    }
    func sync(_ threads: [[String: Any]], after: TimeInterval = 0) throws {
        store.syncCloud(try parse(threads), source: .codexCloud, now: now + after)
    }

    @Test func mapsEveryStatus() throws {
        let s = try parse([
            thread("a", active()),
            thread("b", active("THREAD_ACTIVE_FLAG_WAITING_ON_APPROVAL")),
            thread("c", active("THREAD_ACTIVE_FLAG_WAITING_ON_USER_INPUT")),
            thread("d", ["idle": [:]], name: nil),
            thread("e", ["systemError": [:]]),
            thread("f", ["notLoaded": [:]]),
        ])
        #expect(s.map(\.state) == [.working, .permission, .question, .done, .done, .done])
        #expect(s.map(\.halt) == [nil, nil, nil, nil, .error, nil])
        #expect(s[3].title == "Codex Cloud task")
        #expect(s[0].lastEventAt == now)
    }

    @Test func leavesOutChatsAndSubagents() throws {
        var child = thread("child", active())
        child["parentThreadId"] = "a"
        #expect(try parse([thread("a", active()), thread("chat", active(), originator: "codex_work_mobile"), child]).map(\.id) == ["a"])
    }

    @Test func anEmptyListIsNotAnError() {
        #expect(CodexCloud.parse(Data(#"{"data":{}}"#.utf8)) == [])
        #expect(CodexCloud.parse(Data(#"{"code":16,"message":"no"}"#.utf8)) == nil)
        #expect(CodexCloud.parse(Data("<html>".utf8)) == nil)
    }

    @Test func asksOnlyForCodexCloudTasks() throws {
        let body = try #require(try JSONSerialization.jsonObject(with: CodexCloud.requestBody) as? [String: Any])
        let request = try #require(body["request"] as? [String: Any])
        #expect((body["method"] as? String)?.hasSuffix("ThreadService/ListThreads") == true)
        #expect((request["originators"] as? [String: Any])?["values"] as? [String] == ["codex_cloud"])
    }

    @Test func followsATaskThroughToDone() throws {
        try sync([thread("old", ["idle": [:]], at: -3600), thread("a", active())])
        #expect(store.sessions.map(\.key) == [SessionKey(source: .codexCloud, id: "a")])
        try sync([thread("a", active("THREAD_ACTIVE_FLAG_WAITING_ON_USER_INPUT"), at: 5)], after: 5)
        #expect(store.sessions.first?.state == .question)
        try sync([thread("a", ["idle": [:]], at: 9)], after: 9)
        #expect(store.sessions.first?.state == .done)
        // Idle hours later it's still there; archived (gone from the list) it isn't.
        try sync([thread("a", ["idle": [:]], at: 9)], after: 9000)
        #expect(store.sessions.count == 1)
        try sync([], after: 9001)
        #expect(store.sessions.isEmpty)
    }

    @Test func aTaskPushedOffAFullPageStays() throws {
        try sync([thread("a", active())])
        try sync((0..<CodexCloud.pageSize).map { thread("n\($0)", ["idle": [:]], at: 100) }, after: 100)
        #expect(store.sessions.contains { $0.key.id == "a" })
    }

    @Test func syncingOneProviderLeavesTheOtherAlone() throws {
        store.syncCloud([CloudSession(id: "c", title: "C", state: .working, status: "Working", lastEventAt: now, archived: false)], now: now)
        try sync([])
        #expect(store.sessions.map(\.key.source) == [.cloud])
    }

    @Test(arguments: [Source.cloud, .codexCloud])
    func aStoppedSessionLeavesAfterHalfAnHour(source: Source) {
        let stopped = CloudSession(id: "a", title: "A", state: .done, status: "Hit usage limit", lastEventAt: now,
                                   archived: false, halt: .usageLimit)
        store.syncCloud([stopped], source: source, now: now)
        #expect(store.sessions.first?.isHalted == true)
        store.syncCloud([stopped], source: source, now: now + 29 * 60)
        #expect(store.sessions.count == 1)
        store.syncCloud([stopped], source: source, now: now + 31 * 60)
        #expect(store.sessions.isEmpty)
        store.syncCloud([stopped], source: source, now: now + 32 * 60)
        #expect(store.sessions.isEmpty)
    }

    @Test func linksToTheExactTask() {
        let row = Session(key: SessionKey(source: .codexCloud, id: "6b3557d9"), title: "T", state: .done, status: "", updatedAt: now)
        #expect(DeepLinks.url(for: row, claudeLocalId: nil)?.absoluteString == "codex://threads/6b3557d9?hostId=durable")
        #expect(DeepLinks.bundleId(.codexCloud) == "com.openai.codex")
        #expect(DeepLinks.resumeCommand(for: row.key) == nil)
    }

    @Test func readsCodexsLogin() {
        let file = Data(#"{"tokens":{"access_token":"t","account_id":"acct"}}"#.utf8)
        #expect(CodexLogin.headers(authFile: file) == ["Authorization": "Bearer t", "ChatGPT-Account-Id": "acct"])
        #expect(CodexLogin.headers(authFile: Data(#"{"OPENAI_API_KEY":"k"}"#.utf8)) == nil)
    }

    @Test func aFollowedTaskSurvivesARelaunch() throws {
        try sync([thread("a", active())])
        let data = try JSONEncoder().encode(store.snapshot)
        let other = SessionStore()
        other.restore(try JSONDecoder().decode(Persistence.Snapshot.self, from: data))
        #expect(other.sessions == store.sessions && other.codexCloudSince == store.codexCloudSince)
    }
}
