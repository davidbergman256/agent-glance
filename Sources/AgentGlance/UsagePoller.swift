import AgentGlanceCore
import Foundation

/// Fetches Claude and Codex plan usage (the 5-hour and weekly limits) once a minute (Claude
/// backing off when rate limited), using each tool's own login, read-only: for Claude the
/// claude CLI's keychain item while current, else the login the Claude app passes to its
/// Claude Code processes; for Codex `~/.codex/auth.json`. No login is ever refreshed or
/// written here. When Codex's live
/// request fails, the limits Codex last wrote into its session logs are shown instead.
@MainActor
final class UsagePoller {
    private var loop: Task<Void, Never>?
    private let client = UsageClient()
    var sources: () -> Set<Source> = { [] }
    var onUpdate: (ProviderUsage) -> Void = { _ in }
    static let interval: TimeInterval = 60
    private var lastPoll: Date?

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

    private func pollOnce() async {
        lastPoll = Date()
        let wanted = sources()
        async let claude = wanted.contains(.claude) || wanted.contains(.cloud) ? client.claude() : nil
        async let codex = wanted.contains(.codex) ? client.codex() : nil
        if let w = await claude { onUpdate(ProviderUsage(source: .claude, windows: w, fetchedAt: Date())) }
        if let (w, at) = await codex { onUpdate(ProviderUsage(source: .codex, windows: w, fetchedAt: at)) }
    }
}

actor UsageClient {
    private var claudeToken: Credentials.Token?
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// Claude's usage endpoint is rate limited per account (Claude Code reads it too): ask at
    /// most once a minute, and back off further after a 429.
    private var claudeNext = Date.distantPast
    private var claudeRateLimited = 0
    static let claudeMinInterval: TimeInterval = 60

    func claude() async -> [UsageWindow]? {
        guard Date() >= claudeNext else { return nil }
        claudeNext = Date() + Self.claudeMinInterval
        // The login that worked last time first, then the rest (CLI keychain, Claude app).
        var tokens = Credentials.candidates()
        if let last = claudeToken, let i = tokens.firstIndex(where: { $0.token == last.token }) {
            tokens.insert(tokens.remove(at: i), at: 0)
        }
        for token in tokens.prefix(4) {
            let (data, code, retryAfter) = await getClaude(token.token)
            switch code {
            case 200:
                guard let windows = data.flatMap(UsageLimits.parseClaude) else { return nil }
                claudeToken = token
                claudeRateLimited = 0
                return windows
            case 401, 403:
                continue  // an expired login: try the next one
            case 429:
                claudeRateLimited += 1
                claudeNext = Date() + UsageLimits.backoff(failures: claudeRateLimited, retryAfter: retryAfter)
                return nil
            default:
                return nil  // offline or a server error: try again next minute
            }
        }
        return nil
    }

    private func getClaude(_ token: String) async -> (Data?, Int, TimeInterval?) {
        await get(UsageLimits.claudeURL, headers: ["Authorization": "Bearer \(token)", "anthropic-beta": "oauth-2025-04-20"])
    }

    /// Live numbers, or the last ones Codex logged, with when they're from.
    func codex() async -> ([UsageWindow], Date)? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let auth = try? Data(contentsOf: home.appendingPathComponent(".codex/auth.json")),
           let obj = (try? JSONSerialization.jsonObject(with: auth)) as? [String: Any],
           let tokens = obj["tokens"] as? [String: Any], let token = tokens["access_token"] as? String {
            var headers = ["Authorization": "Bearer \(token)"]
            if let account = tokens["account_id"] as? String { headers["ChatGPT-Account-Id"] = account }
            let (data, code, _) = await get(UsageLimits.codexURL, headers: headers)
            if code == 200, let w = data.flatMap(UsageLimits.parseCodex) { return (w, Date()) }
        }
        return Self.lastLogged(in: home.appendingPathComponent(".codex/sessions"))
    }

    /// Body, status code and Retry-After seconds (0 when the request failed outright).
    private func get(_ url: URL, headers: [String: String]) async -> (Data?, Int, TimeInterval?) {
        var request = URLRequest(url: url)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return (nil, 0, nil) }
        return (data, http.statusCode, (http.value(forHTTPHeaderField: "Retry-After")).flatMap(TimeInterval.init))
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
