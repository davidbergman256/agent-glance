import AgentGlanceCore
import Foundation
import Observation

/// Fetches Claude and Codex plan usage (the 5-hour and weekly limits) once a minute, using each
/// tool's own login, read-only: for Claude the claude CLI's keychain item while current, else
/// the login the Claude app passes to its Claude Code processes; for Codex `~/.codex/auth.json`.
/// No login is ever refreshed or written here. When Codex's live request fails (or isn't
/// allowed), the limits Codex last wrote into its session logs are shown instead.
///
/// Reading logins and asking the providers' servers happens only while `liveFetchAllowed`
/// says so: the user has agreed to usage meters. It defaults to `{ false }` so nothing
/// credentialed can run before the app wires it to that consent; until then only the Codex
/// log fallback (local files, no login) runs.
@MainActor @Observable
final class UsagePoller {
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let client = UsageClient()
    @ObservationIgnored var sources: () -> Set<Source> = { [] }
    /// Whether logins may be read and the usage endpoints asked (the user's consent and the
    /// "Show usage limits" setting). When false: no keychain, `auth.json` or process
    /// environment reads, and no network.
    @ObservationIgnored var liveFetchAllowed: () -> Bool = { false }
    @ObservationIgnored var onUpdate: (ProviderUsage) -> Void = { _ in }
    /// Why the last live fetch per provider failed (absent when it worked or wasn't tried),
    /// shown in the meters' hover text.
    private(set) var failures: [Source: UsageFailure] = [:]
    static let interval: TimeInterval = 60
    @ObservationIgnored private var lastPoll: Date?

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// When the list opens: refresh if the numbers are more than 20 s old.
    func refreshIfStale() {
        guard let last = lastPoll, Date().timeIntervalSince(last) > 20 else { return }
        Task { await pollOnce() }
    }

    /// Polls now (for example right after the user turns usage limits on). Each provider's own
    /// minimum interval and backoff still apply.
    func refreshNow() {
        Task { await pollOnce() }
    }

    /// Lets the keychain be asked again after it failed (denied, locked, prompt cancelled).
    /// Wire to the user turning usage limits back on, or to an explicit retry.
    func resetKeychainBackoff() {
        Credentials.resetKeychainBackoff()
    }

    private func pollOnce() async {
        lastPoll = Date()
        let wanted = sources()
        let live = liveFetchAllowed()
        if !live {
            await client.forget()
            if !failures.isEmpty { failures = [:] }
        }
        let wantClaude = live && (wanted.contains(.claude) || wanted.contains(.cloud))
        async let claude = wantClaude ? client.claude() : UsageFetch()
        async let codex = wanted.contains(.codex) ? client.codex(live: live) : UsageFetch()
        apply(await claude, source: .claude)
        apply(await codex, source: .codex)
    }

    private func apply(_ fetch: UsageFetch, source: Source) {
        let enabled = sources()
        guard !Task.isCancelled, enabled.contains(source) || (source == .claude && enabled.contains(.cloud)) else { return }
        if let (windows, at) = fetch.usage { onUpdate(ProviderUsage(source: source, windows: windows, fetchedAt: at)) }
        // Only assign on a change, so the open list isn't redrawn by every poll.
        let next: UsageFailure?
        switch fetch.report {
        case .unchanged: return
        case .ok: next = nil
        case .failed(let failure): next = failure
        }
        if failures[source] != next { failures[source] = next }
    }
}

/// What one poll of a provider produced: numbers (live or logged) and how the live request went.
struct UsageFetch: Sendable {
    enum Report: Sendable { case unchanged, ok, failed(UsageFailure) }
    var usage: ([UsageWindow], Date)?
    var report: Report = .unchanged
}

actor UsageClient {
    /// The login that worked last (the keychain and process table are read only when it stops).
    private var claudeToken: String?
    private let session = TokenRedirectGuard.session()
    /// Bumped by `forget()`, so a request that was in flight when it ran doesn't keep its login.
    private var generation = 0

    /// Each provider is asked at most once a minute, less often after 429s or client errors
    /// (`UsageLimits.nextAttemptDelay`).
    private var claudeNext = Date.distantPast
    private var codexNext = Date.distantPast
    private var claudeRateLimited = 0
    private var codexRateLimited = 0

    /// Drops the remembered login (consent withdrawn or usage limits turned off).
    func forget() {
        generation += 1
        claudeToken = nil
    }

    func claude() async -> UsageFetch {
        guard Date() >= claudeNext else { return UsageFetch() }
        claudeNext = Date() + UsageLimits.minInterval
        let started = generation
        let attempt = await Credentials.firstAccepted(remembered: claudeToken, attempt: { await self.getClaude($0) },
                                                      refused: { $0.status == 401 || $0.status == 403 })
        let answer: Answer
        switch attempt {
        case .noLogin(let keychainPaused):
            claudeToken = nil
            return UsageFetch(report: .failed(keychainPaused ? .keychainUnavailable : .noLogin))
        case .refused(let refusal):
            claudeToken = nil
            answer = refusal
        case .accepted(let accepted, let login):
            if generation == started, !Task.isCancelled { claudeToken = login }
            answer = accepted
        }
        claudeRateLimited = answer.status == 429 ? claudeRateLimited + 1 : 0
        claudeNext = Date() + UsageLimits.nextAttemptDelay(status: answer.status, rateLimitedInARow: claudeRateLimited,
                                                            retryAfter: answer.retryAfter)
        if answer.status == 200, let windows = answer.data.flatMap(UsageLimits.parseClaude) {
            return UsageFetch(usage: (windows, Date()), report: .ok)
        }
        return UsageFetch(report: .failed(UsageFailure(status: answer.status)))
    }

    private func getClaude(_ token: String) async -> Answer {
        await get(UsageLimits.claudeURL, headers: ["Authorization": "Bearer \(token)", "anthropic-beta": "oauth-2025-04-20"])
    }

    /// Live numbers (only when `live`), else or when that fails the last ones Codex logged,
    /// with when they're from.
    func codex(live: Bool) async -> UsageFetch {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var fetch = UsageFetch()
        if live, Date() >= codexNext {
            codexNext = Date() + UsageLimits.minInterval
            fetch = await codexLive(authFile: home.appendingPathComponent(".codex/auth.json"))
            if fetch.usage != nil { return fetch }
        }
        fetch.usage = Self.lastLogged(in: home.appendingPathComponent(".codex/sessions"))
        return fetch
    }

    private func codexLive(authFile: URL) async -> UsageFetch {
        guard let auth = try? Data(contentsOf: authFile),
              let obj = (try? JSONSerialization.jsonObject(with: auth)) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any], let token = tokens["access_token"] as? String, !token.isEmpty
        else { return UsageFetch(report: .failed(.noLogin)) }
        var headers = ["Authorization": "Bearer \(token)"]
        if let account = tokens["account_id"] as? String { headers["ChatGPT-Account-Id"] = account }
        let answer = await get(UsageLimits.codexURL, headers: headers)
        codexRateLimited = answer.status == 429 ? codexRateLimited + 1 : 0
        codexNext = Date() + UsageLimits.nextAttemptDelay(status: answer.status, rateLimitedInARow: codexRateLimited,
                                                           retryAfter: answer.retryAfter)
        if answer.status == 200, let windows = answer.data.flatMap(UsageLimits.parseCodex) {
            return UsageFetch(usage: (windows, Date()), report: .ok)
        }
        return UsageFetch(report: .failed(UsageFailure(status: answer.status)))
    }

    /// Body, status code (0 when the request failed outright) and Retry-After seconds.
    struct Answer: Sendable {
        var data: Data?
        var status: Int
        var retryAfter: TimeInterval?
    }

    private func get(_ url: URL, headers: [String: String]) async -> Answer {
        var request = URLRequest(url: url)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return Answer(data: nil, status: 0) }
        return Answer(data: data, status: http.statusCode,
                      retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
    }

    /// The newest session log (`sessions/YYYY/MM/DD/*.jsonl`) that recorded limits.
    static func lastLogged(in root: URL) -> ([UsageWindow], Date)? {
        let fm = FileManager.default
        func children(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
        }
        var logs: [URL] = []
        outer: for year in children(root) {
            for month in children(year) {
                for day in children(month) {
                    logs += children(day).filter { $0.pathExtension == "jsonl" }
                    if logs.count >= 5 { break outer }
                }
            }
        }
        let byDate = logs.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (url, modified) in byDate {
            guard let tail = TranscriptSignals.readTail(url, bytes: 512 * 1024),
                  let windows = UsageLimits.parseCodexLog(String(decoding: tail, as: UTF8.self)) else { continue }
            return (windows, modified)
        }
        return nil
    }
}
