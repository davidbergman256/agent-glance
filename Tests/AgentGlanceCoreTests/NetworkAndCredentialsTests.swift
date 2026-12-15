import Foundation
import Testing
@testable import AgentGlanceCore

/// Builds a `KERN_PROCARGS2` buffer the way the kernel lays it out: native `int argc`, the
/// executable path, NUL padding, the arguments, the environment, then trailing NULs.
private func procargs2(argc: Int32? = nil, path: String, padding: Int = 3, args: [String], env: [String], trailing: [String] = []) -> Data {
    var data = withUnsafeBytes(of: argc ?? Int32(args.count)) { Data($0) }
    data += Data(path.utf8) + Data([0]) + Data(repeating: 0, count: padding)
    for a in args { data += Data(a.utf8) + Data([0]) }
    for e in env { data += Data(e.utf8) + Data([0]) }
    data += Data([0])
    for t in trailing { data += Data(t.utf8) + Data([0]) }
    return data + Data(repeating: 0, count: 5)
}

struct ProcessArgumentsTests {
    @Test func parsesTheKernelLayout() throws {
        let buffer = procargs2(path: "/usr/local/bin/claude", args: ["claude", "--resume", "565b2962-feb9-4922-9a0b-faf4223f072d"],
                               env: ["HOME=/Users/x", "CLAUDE_CODE_OAUTH_TOKEN=from-env"])
        let parsed = try #require(ProcessArguments(procargs2: buffer))
        #expect(parsed.executablePath == "/usr/local/bin/claude")
        #expect(parsed.arguments == ["claude", "--resume", "565b2962-feb9-4922-9a0b-faf4223f072d"])
        #expect(parsed.environment == ["HOME=/Users/x", "CLAUDE_CODE_OAUTH_TOKEN=from-env"])
        #expect(parsed.environmentValue("CLAUDE_CODE_OAUTH_TOKEN") == "from-env")
        #expect(SessionProcesses.sessionId(in: parsed) == "565b2962-feb9-4922-9a0b-faf4223f072d")
    }

    @Test func tokensAreTakenOnlyFromTheEnvironment() throws {
        // An argument that looks like a variable is not one.
        let inArgs = procargs2(path: "/bin/sh", args: ["sh", "-c", "x", "CLAUDE_CODE_OAUTH_TOKEN=from-argv"], env: ["HOME=/x"])
        let parsed = try #require(ProcessArguments(procargs2: inArgs))
        #expect(parsed.environmentValue("CLAUDE_CODE_OAUTH_TOKEN") == nil)
        // A name that merely ends with the wanted one doesn't match either.
        let suffix = try #require(ProcessArguments(procargs2: procargs2(path: "/bin/sh", args: ["sh"],
                                                                        env: ["NOT_CLAUDE_CODE_OAUTH_TOKEN=x"])))
        #expect(suffix.environmentValue("CLAUDE_CODE_OAUTH_TOKEN") == nil)
        // An empty value counts as absent.
        let empty = try #require(ProcessArguments(procargs2: procargs2(path: "/bin/sh", args: ["sh"],
                                                                       env: ["CLAUDE_CODE_OAUTH_TOKEN="])))
        #expect(empty.environmentValue("CLAUDE_CODE_OAUTH_TOKEN") == nil)
    }

    @Test func environmentEndsAtTheFirstEmptyString() throws {
        let buffer = procargs2(path: "/bin/sh", padding: 0, args: ["sh"], env: ["A=1"], trailing: ["CLAUDE_CODE_OAUTH_TOKEN=after-end"])
        let parsed = try #require(ProcessArguments(procargs2: buffer))
        #expect(parsed.environment == ["A=1"])
        #expect(parsed.environmentValue("CLAUDE_CODE_OAUTH_TOKEN") == nil)
    }

    @Test func rejectsMalformedBuffers() {
        #expect(ProcessArguments(procargs2: Data([1, 0])) == nil)
        #expect(ProcessArguments(procargs2: withUnsafeBytes(of: Int32(-1)) { Data($0) }) == nil)
        // argc says 5 but the buffer ends after two arguments.
        var short = withUnsafeBytes(of: Int32(5)) { Data($0) }
        short += Data("/bin/sh\0sh\0-c\0".utf8)
        #expect(ProcessArguments(procargs2: short) == nil)
    }

    @Test func readsALiveProcessEnvironmentNotItsArguments() throws {
        // The hook binary, waiting on stdin: macOS hides the environment of its own platform
        // binaries (bash, sleep) from `KERN_PROCARGS2`, but not of a program like this one.
        let name = "AG_TEST_\(UUID().uuidString.prefix(8))"
        let p = Process()
        p.executableURL = hookBinary
        p.arguments = ["--socket", "/nonexistent/agent-glance-test.sock", "\(name)=from-argv"]
        p.environment = ["HOME": NSTemporaryDirectory(), name: "from-env"]
        let stdin = Pipe()
        p.standardInput = stdin
        try p.run()
        defer {
            try? stdin.fileHandleForWriting.close()
            p.waitUntilExit()
        }
        Thread.sleep(forTimeInterval: 0.2)
        let ours = try #require(SessionProcesses.arguments(p.processIdentifier))
        #expect(ours.executablePath == hookBinary.path)
        #expect(ours.arguments.last == "\(name)=from-argv")
        #expect(ours.environmentValue(name) == "from-env")
        #expect(SessionProcesses.environmentValues(name, processName: "agent-glance-hook") == ["from-env"])
    }
}

struct UsageNetworkPolicyTests {
    @Test func cacheSkipsAProviderItCannotRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let json = #"""
        [{"source":"future-tool","windows":[],"fetchedAt":1796990000},
         {"source":"codex","windows":"broken","fetchedAt":1796990000},
         {"source":"claude","windows":[{"label":"5h","percent":15,"resetsAt":1797000000}],"fetchedAt":1796990000}]
        """#
        try Data(json.utf8).write(to: url)
        let loaded = UsageLimits.loadCache(from: url)
        #expect(loaded == [ProviderUsage(source: .claude,
                                         windows: [UsageWindow(label: "5h", percent: 15, resetsAt: Date(timeIntervalSince1970: 1_797_000_000))],
                                         fetchedAt: Date(timeIntervalSince1970: 1_796_990_000))])
        try Data("not json".utf8).write(to: url)
        #expect(UsageLimits.loadCache(from: url).isEmpty)
    }

    @Test func retryPacing() {
        #expect(UsageLimits.nextAttemptDelay(status: 200) == 60)
        #expect(UsageLimits.nextAttemptDelay(status: 0) == 60)
        #expect(UsageLimits.nextAttemptDelay(status: 500) == 60)
        #expect(UsageLimits.nextAttemptDelay(status: 401) == 60)
        #expect(UsageLimits.nextAttemptDelay(status: 403) == 60)
        // Other client errors won't fix themselves within a minute.
        #expect(UsageLimits.nextAttemptDelay(status: 404) == 1800)
        #expect(UsageLimits.nextAttemptDelay(status: 400) == 1800)
        #expect(UsageLimits.nextAttemptDelay(status: 410, retryAfter: 3600) == 3600)
        #expect(UsageLimits.nextAttemptDelay(status: 429, rateLimitedInARow: 1) == 120)
        #expect(UsageLimits.nextAttemptDelay(status: 429, rateLimitedInARow: 3) == 480)
        #expect(UsageLimits.nextAttemptDelay(status: 429, rateLimitedInARow: 1, retryAfter: 900) == 900)
    }

    @Test func failureReasons() {
        #expect(UsageFailure(status: 0) == .offline)
        #expect(UsageFailure(status: 200) == .unrecognizedResponse)
        #expect(UsageFailure(status: 503) == .http(503))
        #expect(UsageFailure.http(503).hoverText == "Last refresh failed: HTTP 503")
        #expect(UsageFailure.http(401).message == "login refused (HTTP 401)")
        #expect(UsageFailure.http(429).message.contains("rate limited"))
        #expect(UsageFailure.noLogin.message == "no login found on this Mac")
        #expect(UsageFailure.unrecognizedResponse.message == "unrecognized response")
        #expect(UsageFailure.keychainUnavailable.message.contains("keychain"))
    }

    @Test func keychainStopsAfterARealFailureUntilReset() {
        #expect(KeychainAnswer(exitStatus: 0) == .found)
        #expect(KeychainAnswer(exitStatus: 44) == .notFound)
        #expect(KeychainAnswer(exitStatus: 51) == .failed)  // denied
        #expect(KeychainAnswer(exitStatus: 128) == .failed)  // prompt cancelled
        #expect(KeychainAnswer(exitStatus: nil) == .failed)  // didn't run or timed out

        var backoff = KeychainBackoff()
        backoff.record(.notFound)
        #expect(!backoff.paused)  // no login is normal: ask again next time
        backoff.record(.found)
        #expect(!backoff.paused)
        backoff.record(.failed)
        #expect(backoff.paused)
        backoff.record(.found)
        #expect(backoff.paused)  // only an explicit reset resumes
        backoff.reset()
        #expect(!backoff.paused)
    }

    @Test func tokenRequestsOnlyFollowSameHostHttpsRedirects() {
        let api = URL(string: "https://api.anthropic.com/api/oauth/usage")
        #expect(RedirectPolicy.allows(from: api, to: URL(string: "https://api.anthropic.com/v2/usage"), carriesToken: true))
        #expect(RedirectPolicy.allows(from: api, to: URL(string: "https://API.anthropic.com/x"), carriesToken: true))
        #expect(!RedirectPolicy.allows(from: api, to: URL(string: "https://evil.example/x"), carriesToken: true))
        #expect(!RedirectPolicy.allows(from: api, to: URL(string: "https://anthropic.com/x"), carriesToken: true))
        #expect(!RedirectPolicy.allows(from: api, to: URL(string: "http://api.anthropic.com/x"), carriesToken: true))
        #expect(!RedirectPolicy.allows(from: nil, to: URL(string: "https://api.anthropic.com/x"), carriesToken: true))
        #expect(RedirectPolicy.allows(from: api, to: URL(string: "https://elsewhere.example/x"), carriesToken: false))
    }
}

struct CloudPollScheduleTests {
    @Test func idleIsSlowerThanBusy() {
        let s = CloudPollSchedule()
        #expect(s.nextDelay(busy: true) == 1)
        #expect(s.nextDelay(busy: false) == 10)
    }

    @Test func failuresBackOffAndSuccessResets() {
        var s = CloudPollSchedule()
        s.recordFailure(status: 500)
        #expect(s.nextDelay(busy: true) == 10)
        s.recordFailure(status: nil)
        #expect(s.nextDelay(busy: false) == 20)
        for _ in 0..<5 { s.recordFailure(status: 502) }
        #expect(s.nextDelay(busy: false) == 60)
        s.recordFailure(status: 429, retryAfter: 120)
        #expect(s.nextDelay(busy: false) == 120)
        s.recordSuccess()
        #expect(s.nextDelay(busy: false) == 10)
        #expect(s.failures == 0)
    }

    @Test func givesUpAfterFiveGoneAnswersInARow() {
        var s = CloudPollSchedule()
        for _ in 0..<4 { s.recordFailure(status: 404) }
        #expect(!s.givenUp)
        s.recordFailure(status: 500)  // anything else breaks the run
        #expect(s.goneInARow == 0)
        for _ in 0..<4 { s.recordFailure(status: 410) }
        #expect(!s.givenUp)
        s.recordFailure(status: 404)
        #expect(s.givenUp)
        #expect(CloudPollSchedule.unavailableMessage == "Cloud sessions unavailable: the API may have changed.")

        var t = CloudPollSchedule()
        for _ in 0..<4 { t.recordFailure(status: 404) }
        t.recordSuccess()
        t.recordFailure(status: 404)
        #expect(!t.givenUp)
    }
}
