import Foundation
import Testing
@testable import AgentGlanceCore

/// A defaults domain of its own per test, removed afterwards.
private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
    let name = "agentglance.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    try body(defaults)
}

/// Settings migration and consent (spec D4).
struct SettingsMigrationTests {
    @Test func freshInstallStaysPrivacyFirst() {
        withDefaults { d in
            #expect(!SettingsMigration.run(d))
            #expect(!SettingsMigration.consentRecorded(d))
            for key in [SettingsKeys.showUsageLimits, SettingsKeys.checkForUpdates] + Source.allCases.map(SettingsKeys.source) {
                #expect(d.object(forKey: key) == nil, "\(key)")
            }
        }
    }

    @Test func existingInstallKeepsWhatItHad() {
        withDefaults { d in
            d.set(true, forKey: SettingsKeys.hooksConsentAsked)
            d.set(false, forKey: SettingsKeys.source(.codex))  // turned off by the user
            #expect(SettingsMigration.run(d))
            #expect(SettingsMigration.consentRecorded(d))
            #expect(d.bool(forKey: SettingsKeys.showUsageLimits))
            #expect(d.bool(forKey: SettingsKeys.checkForUpdates))
            #expect(d.bool(forKey: SettingsKeys.source(.claude)))
            #expect(d.bool(forKey: SettingsKeys.source(.cloud)))  // defaulted to on before
            #expect(d.object(forKey: SettingsKeys.source(.codex)) as? Bool == false)
        }
    }

    @Test func migratesOnlyOnce() {
        withDefaults { d in
            d.set(true, forKey: SettingsKeys.hooksConsentAsked)
            #expect(SettingsMigration.run(d))
            d.set(false, forKey: SettingsKeys.showUsageLimits)  // the user turns it off later
            #expect(!SettingsMigration.run(d))
            #expect(d.object(forKey: SettingsKeys.showUsageLimits) as? Bool == false)
        }
    }

    @Test func answeredNewQuestionIsNotMigrated() {
        withDefaults { d in
            d.set(true, forKey: SettingsKeys.hooksConsentAsked)
            d.set(SettingsMigration.currentConsentVersion, forKey: SettingsKeys.consentVersion)
            #expect(!SettingsMigration.run(d))
            #expect(d.object(forKey: SettingsKeys.showUsageLimits) == nil)
            #expect(SettingsMigration.consentRecorded(d))
        }
    }
}

/// GitHub release parsing, version comparison and scheduling for the update check (spec D6).
struct UpdateCheckTests {
    func release(_ fields: String) -> Data { Data("{\(fields)}".utf8) }

    @Test func parsesPublishedRelease() throws {
        let r = try #require(GitHubRelease(json: release("""
        "tag_name": "v1.4.0", "html_url": "https://github.com/o/r/releases/tag/v1.4.0",
        "draft": false, "prerelease": false, "assets": [], "body": "notes"
        """)))
        #expect(r.version == AppVersion("1.4.0"))
        #expect(r.page.absoluteString == "https://github.com/o/r/releases/tag/v1.4.0")
    }

    @Test func refusesDraftsPrereleasesAndOddAnswers() {
        let page = #""html_url": "https://github.com/o/r/releases/tag/v2.0.0""#
        #expect(GitHubRelease(json: release(#""tag_name": "v2.0.0", "draft": true, "# + page)) == nil)
        #expect(GitHubRelease(json: release(#""tag_name": "v2.0.0", "prerelease": true, "# + page)) == nil)
        #expect(GitHubRelease(json: release(#""tag_name": "nightly", "# + page)) == nil)
        #expect(GitHubRelease(json: release(#""tag_name": "v2.0.0", "html_url": "https://evil.example/x""#)) == nil)
        #expect(GitHubRelease(json: release(#""tag_name": "v2.0.0", "html_url": "http://github.com/o/r""#)) == nil)
        #expect(GitHubRelease(json: release(#""message": "Not Found""#)) == nil)
        #expect(GitHubRelease(json: Data("not json".utf8)) == nil)
    }

    @Test func comparesWithTheRunningVersion() {
        let page = URL(string: "https://github.com/o/r/releases/tag/v1.2.0")!
        let latest = GitHubRelease(version: AppVersion("1.2.0")!, page: page)
        #expect(UpdateCheckResult.compare(current: AppVersion("1.1.9")!, latest: latest) == .available(latest))
        #expect(UpdateCheckResult.compare(current: AppVersion("1.2")!, latest: latest) == .upToDate(current: AppVersion("1.2")!))
        #expect(UpdateCheckResult.compare(current: AppVersion("1.3.0")!, latest: latest) == .upToDate(current: AppVersion("1.3.0")!))
        // A pre-release of the same number is older than the final release; build metadata isn't.
        #expect(UpdateCheckResult.compare(current: AppVersion("1.2.0-beta.1")!, latest: latest) == .available(latest))
        #expect(UpdateCheckResult.compare(current: AppVersion("1.2.0+abc")!, latest: latest) == .upToDate(current: AppVersion("1.2.0")!))
        #expect(UpdateCheckResult.compare(current: AppVersion("1.3.0-beta.1")!, latest: latest) == .upToDate(current: AppVersion("1.3.0")!))
        let prereleaseLatest = GitHubRelease(version: AppVersion("1.2.0-rc.1")!, page: page)
        #expect(UpdateCheckResult.compare(current: AppVersion("1.2.0-beta.1")!, latest: prereleaseLatest)
            == .upToDate(current: AppVersion("1.2.0")!))
        #expect(UpdateCheckResult.upToDate(current: AppVersion("1.2.0")!).notice == "You're up to date (v1.2.0).")
        #expect(UpdateCheckResult.menuTitle(latest) == "Update available: Agent Glance 1.2.0…")
    }

    @Test func failureWording() {
        #expect(UpdateCheckResult.failure(status: 0) == .failed("no connection"))
        #expect(UpdateCheckResult.failure(status: 404).notice == "Couldn't check for updates: no published release found.")
        #expect(UpdateCheckResult.failure(status: 500).notice.contains("HTTP 500"))
    }

    @Test func checksAtMostDailyAndNotRightAtLaunch() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdateSchedule.delay(lastCheck: nil, now: now) == 0)
        #expect(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(-3600), now: now) == 23 * 3600)
        #expect(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(-25 * 3600), now: now) == 0)
        #expect(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(600), now: now) == 0)  // clock moved back
        #expect(UpdateSchedule.firstDelay(lastCheck: nil, now: now) == 60)
        #expect(UpdateSchedule.firstDelay(lastCheck: now.addingTimeInterval(-3600), now: now) == 23 * 3600)
    }

    @Test func repositoryIsPlainOwnerAndName() throws {
        let repo = try #require(GitHubRepository("davidbergman256/agent-glance"))
        #expect(repo.newIssue.absoluteString == "https://github.com/davidbergman256/agent-glance/issues/new")
        #expect(repo.latestReleaseAPI.absoluteString == "https://api.github.com/repos/davidbergman256/agent-glance/releases/latest")
        for bad in ["", "a", "a/b/c", "a/", "/b", "a/..", "a b/c", "a/b?x=1", "evil.com#/x", "a/b@c"] {
            #expect(GitHubRepository(bad) == nil, "\(bad)")
        }
    }
}

/// Menu health lines, the empty list, second launches and debug info (spec D5).
struct AppShellTextTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func sourceHealthLines() {
        #expect(SourceHealth.subtitle(source: .claude, enabled: false, hooksCurrent: false, lastEventAt: nil) == nil)
        #expect(SourceHealth.subtitle(source: .claude, enabled: true, hooksCurrent: false, lastEventAt: now) == SourceHealth.needsRepair)
        #expect(SourceHealth.subtitle(source: .claude, enabled: true, hooksCurrent: true, lastEventAt: nil) == "No events yet")
        #expect(SourceHealth.subtitle(source: .codex, enabled: true, hooksCurrent: true, lastEventAt: nil)
            == "No events yet — approve the hooks in Codex")
        #expect(SourceHealth.subtitle(source: .claude, enabled: true, hooksCurrent: true,
                                      lastEventAt: now.addingTimeInterval(-200), now: now) == "Last event 3 min ago")
        #expect(SourceHealth.subtitle(source: .cloud, enabled: true, hooksCurrent: false, lastEventAt: nil) == nil)
        #expect(SourceHealth.subtitle(source: .cloud, enabled: true, hooksCurrent: false, lastEventAt: nil,
                                      cloudProblem: "No Claude login found") == "No Claude login found")
    }

    @Test func ages() {
        #expect(SourceHealth.age(since: now.addingTimeInterval(-5), now: now) == "just now")
        #expect(SourceHealth.age(since: now.addingTimeInterval(5), now: now) == "just now")
        #expect(SourceHealth.age(since: now.addingTimeInterval(-7200), now: now) == "2 h ago")
        #expect(SourceHealth.age(since: now.addingTimeInterval(-3 * 86_400), now: now) == "3 d ago")
    }

    @Test func emptyList() {
        #expect(EmptyState.of(enabled: [.claude], consentRecorded: false, codexHasEvents: false) == .notConnected)
        #expect(EmptyState.of(enabled: [], consentRecorded: true, codexHasEvents: false) == .notConnected)
        #expect(EmptyState.of(enabled: [.claude, .codex], consentRecorded: true, codexHasEvents: true)
            == .waiting(message: "New Claude Code and Codex sessions will appear here.", codexHint: nil))
        #expect(EmptyState.of(enabled: [.codex], consentRecorded: true, codexHasEvents: false)
            == .waiting(message: "New Codex sessions will appear here.", codexHint: EmptyState.codexHint))
        #expect(EmptyState.of(enabled: [.cloud], consentRecorded: true, codexHasEvents: false)
            == .waiting(message: "New Claude Code sessions will appear here.", codexHint: nil))
    }

    @Test func secondLaunchNotice() {
        let own = "/Applications/Agent Glance.app"
        #expect(SecondLaunch.notice(otherPath: own, otherVersion: "1.0.0", ownPath: own, ownVersion: "1.0.0") == nil)
        #expect(SecondLaunch.notice(otherPath: own + "/", otherVersion: "1.0.0", ownPath: own, ownVersion: "1.0.0") == nil)
        #expect(SecondLaunch.notice(otherPath: "/tmp/Agent Glance.app", otherVersion: "1.0.0", ownPath: own, ownVersion: "1.0.0")
            == "Another copy (v1.0.0) was opened. Quit this one to switch.")
        #expect(SecondLaunch.notice(otherPath: own, otherVersion: "1.1.0", ownPath: own, ownVersion: "1.0.0")
            == "Another copy (v1.1.0) was opened. Quit this one to switch.")
        // Whatever another process posts is never repeated verbatim.
        #expect(SecondLaunch.notice(otherPath: nil, otherVersion: "<script>", ownPath: own, ownVersion: "1.0.0")
            == "Another copy was opened. Quit this one to switch.")
    }

    @Test func debugInfoKeepsTheHomeFolderOut() {
        var info = DebugInfo()
        info.version = "1.2.3"
        info.build = "40"
        info.commit = "abc123"
        info.home = "/Users/someone"
        info.bundlePath = "/Users/someone/Applications/Agent Glance.app"
        info.now = now
        info.sources = [
            .init(source: .claude, enabled: true, hooksCurrent: true, lastEventAt: now.addingTimeInterval(-120)),
            .init(source: .codex, enabled: true, hooksCurrent: false, lastEventAt: nil),
            .init(source: .cloud, enabled: false, hooksCurrent: nil, lastEventAt: nil),
        ]
        info.settings = [("showUsageLimits", "true")]
        info.usageFailures = [("Claude", "no login found on this Mac")]
        let text = info.text
        #expect(!text.contains("someone"))
        #expect(text.contains("App: ~/Applications/Agent Glance.app"))
        #expect(text.contains("in Applications: true"))
        #expect(text.contains("Agent Glance 1.2.3 (build 40, abc123)"))
        #expect(text.contains("Source claude: on, hooks current, last event 2 min ago"))
        #expect(text.contains("Source codex: on, hooks need repair, no events"))
        #expect(text.contains("Source cloud: off"))
        #expect(text.contains("Usage Claude: last refresh failed: no login found on this Mac"))
        #expect(DebugInfo.tilde("/Users/someoneelse/x", home: "/Users/someone") == "/Users/someoneelse/x")
        #expect(DebugInfo.tilde("/Users/someone", home: "/Users/someone/") == "~")
    }

    @Test func socketLogNamesTheEventOnly() {
        let data = Data(#"{"source":"claude","payload":{"hook_event_name":"Stop","prompt":"secret"}}"#.utf8)
        #expect(EventSocketServer.eventName(in: data) == "Stop")
        #expect(EventSocketServer.eventName(in: Data(#"{"payload":{"hook_event_name":"a b\n"}}"#.utf8)) == nil)
        #expect(EventSocketServer.eventName(in: Data("x".utf8)) == nil)
    }
}
