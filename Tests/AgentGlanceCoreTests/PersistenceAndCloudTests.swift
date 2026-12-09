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
