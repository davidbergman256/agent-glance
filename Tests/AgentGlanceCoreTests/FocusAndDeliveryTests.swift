import Darwin
import Testing
@testable import AgentGlanceCore

struct FocusRouteTests {
    @Test func sessionWithLinkAndAppOpensByLink() {
        #expect(FocusRoute.choose(hasDeepLink: true, appInstalled: true, host: .agentApp, process: .running) == .deepLink)
        #expect(FocusRoute.choose(hasDeepLink: true, appInstalled: true, host: nil, process: .unknown) == .deepLink)
    }

    @Test func liveSessionInATerminalGoesToTheTerminalEvenWithALink() {
        // A Codex thread (always linkable) or a resumed Claude session running in Terminal:
        // that's where the person is working.
        #expect(FocusRoute.choose(hasDeepLink: true, appInstalled: true, host: .other, process: .running) == .activateHost)
        #expect(FocusRoute.choose(hasDeepLink: false, appInstalled: false, host: .other, process: .running) == .activateHost)
    }

    @Test func noLinkButUnderTheAgentAppActivatesTheApp() {
        #expect(FocusRoute.choose(hasDeepLink: false, appInstalled: true, host: .agentApp, process: .running) == .activateHost)
    }

    @Test func missingAppNeverOpensALink() {
        #expect(FocusRoute.choose(hasDeepLink: true, appInstalled: false, host: nil, process: .running)
                == .nothing(.hostNotFound))
    }

    @Test func nothingToOpenSaysWhy() {
        #expect(FocusRoute.choose(hasDeepLink: false, appInstalled: true, host: nil, process: .running) == .nothing(.hostNotFound))
        #expect(FocusRoute.choose(hasDeepLink: false, appInstalled: true, host: nil, process: .unknown) == .nothing(.hostNotFound))
        #expect(FocusRoute.choose(hasDeepLink: false, appInstalled: true, host: nil, process: .ended) == .nothing(.ended))
    }
}

struct FocusOutcomeTests {
    @Test func noticesAreHonest() {
        #expect(FocusOutcome.verified.notice == nil)
        #expect(FocusOutcome.opened(app: "Claude").notice == nil)
        #expect(FocusOutcome.unconfirmed(app: "Claude").notice == "Opened Claude, but couldn't confirm the session.")
        #expect(FocusOutcome.host(app: "Terminal").notice == "Opened Terminal; Agent Glance can't pick the tab.")
        #expect(FocusOutcome.hostNotFound.notice == "This session runs in a terminal Agent Glance can't find.")
        // When nothing was opened, no notice says something was.
        for outcome in [FocusOutcome.hostNotFound, .ended] {
            #expect(outcome.notice?.contains("Opened") == false)
            #expect(outcome.copiedNotice(title: "Fix login")?.contains("Opened") == false)
        }
    }

    @Test func copiedNoticesSayTheTextWasCopied() {
        let outcomes: [FocusOutcome] = [.opened(app: "Claude"), .unconfirmed(app: "Claude"), .host(app: "iTerm2"), .hostNotFound, .ended]
        for outcome in outcomes {
            #expect(outcome.copiedNotice(title: "Fix login")?.contains("Text copied") == true)
        }
        #expect(FocusOutcome.verified.copiedNotice(title: "Fix login") == nil)
        #expect(FocusOutcome.unconfirmed(app: "Claude").copiedNotice(title: "Fix login") == "Couldn't reach Fix login. Text copied.")
        #expect(FocusOutcome.host(app: "Ghostty").copiedNotice(title: "Fix login")
                == "Opened Ghostty; Agent Glance can't pick the tab. Text copied: paste it there.")
    }
}

struct ProcessAncestryTests {
    /// claude (40) → zsh (30) → login (20) → Terminal (10) → launchd (1)
    let parents: [Int32: Int32] = [40: 30, 30: 20, 20: 10, 10: 1]

    @Test func findsTheFirstAcceptedAncestor() {
        let found = ProcessAncestry.first(from: 40, parent: { parents[$0] }, where: { $0 == 10 || $0 == 20 })
        #expect(found == 20)
    }

    @Test func includesTheStartingProcess() {
        #expect(ProcessAncestry.first(from: 40, parent: { parents[$0] }, where: { $0 == 40 }) == 40)
    }

    @Test func stopsAtLaunchdAndNeverAcceptsIt() {
        #expect(ProcessAncestry.first(from: 40, parent: { parents[$0] }, where: { $0 == 1 }) == nil)
    }

    @Test func stopsOnUnreadableParentLoopAndLimit() {
        #expect(ProcessAncestry.first(from: 40, parent: { _ in nil }, where: { $0 == 30 }) == nil)
        let loop: [Int32: Int32] = [5: 6, 6: 5]
        var visits = 0
        #expect(ProcessAncestry.first(from: 5, parent: { loop[$0] }, where: { _ in visits += 1; return false }) == nil)
        #expect(visits == 2)
        #expect(ProcessAncestry.first(from: 1000, limit: 3, parent: { $0 - 1 }, where: { $0 == 990 }) == nil)
    }

    @Test func readsTheLiveParent() {
        #expect(ProcessAncestry.parent(of: getpid()) == getppid())
        #expect(ProcessAncestry.parent(of: 0) == nil)
        #expect(ProcessAncestry.parent(of: 99_999_999) == nil)
    }
}

struct ClipboardPolicyTests {
    @Test func restoresWhenUntouched() {
        #expect(ClipboardPolicy.shouldRestore(savedTypes: [["public.utf8-plain-text"]], changeCountAfterWrite: 7, changeCountNow: 7))
        #expect(ClipboardPolicy.shouldRestore(savedTypes: [], changeCountAfterWrite: 7, changeCountNow: 7))
    }

    @Test func leavesALaterCopyAlone() {
        #expect(!ClipboardPolicy.shouldRestore(savedTypes: [["public.utf8-plain-text"]], changeCountAfterWrite: 7, changeCountNow: 8))
    }

    @Test func neverWritesBackASecret() {
        let saved = [["public.png"], ["public.utf8-plain-text", ClipboardPolicy.concealedType]]
        #expect(ClipboardPolicy.isConcealed(itemTypes: saved))
        #expect(!ClipboardPolicy.shouldRestore(savedTypes: saved, changeCountAfterWrite: 7, changeCountNow: 7))
    }

    @Test func temporaryTextIsMarkedForClipboardManagers() {
        #expect(ClipboardPolicy.temporaryMarkers == ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGenerated"])
    }
}

struct PrivateAPIPolicyTests {
    @Test func onlyOnTheTestedVersionAndNotWhenPlain() {
        #expect(PrivateAPIPolicy.allowed(osMajorVersion: 26, plainGlass: false))
        #expect(!PrivateAPIPolicy.allowed(osMajorVersion: 26, plainGlass: true))
        #expect(!PrivateAPIPolicy.allowed(osMajorVersion: 27, plainGlass: false))
        #expect(!PrivateAPIPolicy.allowed(osMajorVersion: 25, plainGlass: false))
    }

    @Test func permissionHelpPointsToTheRightPane() {
        #expect(PermissionHelp.accessibility.contains("Privacy & Security → Accessibility"))
        #expect(PermissionHelp.accessibility.contains("remove it (−) and add it again"))
        #expect(PermissionHelp.microphone.contains("Privacy & Security → Microphone"))
    }
}
