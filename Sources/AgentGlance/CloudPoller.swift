import AgentGlanceCore
import Foundation

/// Follows Claude Code sessions running in the cloud (claude.ai/code, the Claude app's cloud
/// sessions) by listing them from the Claude Code API: every second while one is working or
/// waiting, every 3 s otherwise (one request is ~140 ms and ~20 KB). Failures back off up to a
/// minute, and a 429's Retry-After is honored.
///
/// It signs in with the `claude` command-line tool's own saved login (keychain item
/// "Claude Code-credentials"), read-only. When that login has expired it asks the CLI to
/// renew it (`claude mcp list` renews as a side effect), so the CLI stays the only thing that
/// ever writes its credentials.
@MainActor
final class CloudPoller {
    private var loop: Task<Void, Never>?
    private let client = CloudClient()
    /// Polls faster while a cloud session is working or waiting.
    var busy: () -> Bool = { false }
    var onSessions: ([CloudSession]) -> Void = { _ in }
    var onProblem: (String?) -> Void = { _ in }

    static let busyInterval: TimeInterval = 1
    static let idleInterval: TimeInterval = 3
    static let maxBackoff: TimeInterval = 60
    private var failures = 0
    private var retryAfter: TimeInterval?

    var isRunning: Bool { loop != nil }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                try? await Task.sleep(for: .seconds(self.nextDelay()))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        onProblem(nil)
    }

    func pollOnce() async {
        switch await client.list() {
        case .success(let sessions):
            failures = 0
            retryAfter = nil
            onProblem(nil)
            onSessions(sessions)
        case .failure(let problem):
            // Keep the rows as they are; just say why they may be stale.
            failures += 1
            retryAfter = problem.retryAfter
            onProblem(problem.message)
        }
    }

    private func nextDelay() -> TimeInterval {
        let base = busy() ? Self.busyInterval : Self.idleInterval
        guard failures > 0 else { return base }
        let backoff = min(Self.maxBackoff, Self.idleInterval * pow(2, Double(min(failures, 6) - 1)))
        return max(backoff, retryAfter ?? 0)
    }
}

struct CloudProblem: Error {
    let message: String
    var retryAfter: TimeInterval?
}

actor CloudClient {
    private var lastRenewAttempt: Date?
    private var cached: Credentials.Token?
    static let renewCooldown: TimeInterval = 5 * 60
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    func list() async -> Result<[CloudSession], CloudProblem> {
        if cached == nil || cached!.expired { cached = Credentials.read() }
        guard var creds = cached else {
            return .failure(CloudProblem(message: "Cloud: sign in with the claude CLI (run `claude` once)"))
        }
        if creds.expired, renewIfAllowed(), let fresh = Credentials.read() { creds = fresh; cached = fresh }
        guard let org = Credentials.organizationId() else {
            return .failure(CloudProblem(message: "Cloud: no Claude organization in ~/.claude.json"))
        }
        var result = await fetch(token: creds.token, org: org)
        if case .failure(.unauthorized) = result {
            // Maybe the CLI already renewed (its token in the keychain changed); else ask it to.
            if let fresh = Credentials.read(), fresh.token != creds.token {
                cached = fresh
                result = await fetch(token: fresh.token, org: org)
            } else if renewIfAllowed(), let fresh = Credentials.read() {
                cached = fresh
                result = await fetch(token: fresh.token, org: org)
            }
        }
        switch result {
        case .success(let rows): return .success(rows)
        case .failure(.unauthorized): return .failure(CloudProblem(message: "Cloud: the claude CLI login expired; run `claude` once"))
        case .failure(.other(let text)): return .failure(CloudProblem(message: "Cloud: \(text)"))
        case .failure(.rateLimited(let after)): return .failure(CloudProblem(message: "Cloud: rate limited, retrying", retryAfter: after))
        }
    }

    private enum FetchError: Error { case unauthorized, rateLimited(TimeInterval?), other(String) }

    private func fetch(token: String, org: String) async -> Result<[CloudSession], FetchError> {
        var request = URLRequest(url: CloudSessions.listURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue(org, forHTTPHeaderField: "x-organization-uuid")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { return .failure(.unauthorized) }
            if code == 429 {
                let after = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                return .failure(.rateLimited(after))
            }
            guard code == 200, let rows = CloudSessions.parse(data) else { return .failure(.other("HTTP \(code)")) }
            return .success(rows)
        } catch {
            return .failure(.other("offline"))
        }
    }

    /// Runs the CLI so it renews its own login. At most once every few minutes. True when it
    /// ran: the login is worth re-reading even if the command itself failed (for example
    /// because one of the user's MCP servers didn't start), since renewal happens first.
    private func renewIfAllowed() -> Bool {
        if let last = lastRenewAttempt, Date().timeIntervalSince(last) < Self.renewCooldown { return false }
        lastRenewAttempt = Date()
        guard let claude = Credentials.claudeExecutable() else { return false }
        _ = Shell.run(claude, ["mcp", "list"], timeout: 90, capture: false)
        return true
    }
}

/// The claude CLI's saved login, read through `security` (the same way the CLI reads it, so
/// macOS doesn't ask for keychain access).
enum Credentials {
    struct Token: Equatable { let token: String; let expiresAt: Date?
        var expired: Bool { expiresAt.map { $0 < Date().addingTimeInterval(120) } ?? false }
    }

    /// A login to call claude.ai APIs with: the claude CLI's own (keychain) while it is
    /// current, else the one the Claude app hands the Claude Code processes it runs.
    static func read() -> Token? { candidates().first }

    /// Every usable login, best first. The CLI's keychain login is only kept fresh while the
    /// CLI itself is used; the Claude app renews its own and passes it to each Claude Code
    /// process it starts (`CLAUDE_CODE_OAUTH_TOKEN`), so the newest such process has a current one.
    static func candidates() -> [Token] {
        var tokens: [Token] = []
        if let cli = keychain(), !cli.expired { tokens.append(cli) }
        for value in SessionProcesses.environmentValues("CLAUDE_CODE_OAUTH_TOKEN") where !tokens.contains(where: { $0.token == value }) {
            tokens.append(Token(token: value, expiresAt: nil))
        }
        return tokens
    }

    static func keychain() -> Token? {
        guard let out = Shell.run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"], timeout: 10),
              let obj = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        let expires = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return Token(token: token, expiresAt: expires)
    }

    static func organizationId() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = obj["oauthAccount"] as? [String: Any] else { return nil }
        return account["organizationUuid"] as? String
    }

    static func claudeExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

enum Shell {
    private final class Box: @unchecked Sendable { var data = Data() }

    /// Runs a program and returns its standard output (empty when `capture` is false), or nil
    /// if it failed or timed out.
    static func run(_ path: String, _ args: [String], timeout: TimeInterval, capture: Bool = true) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let out = capture ? Pipe() : nil
        process.standardOutput = out ?? FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        let box = Box()
        let reading = DispatchGroup()
        if let out {
            reading.enter()
            DispatchQueue.global(qos: .utility).async {
                box.data = out.fileHandleForReading.readDataToEndOfFile()
                reading.leave()
            }
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        _ = reading.wait(timeout: .now() + 2)
        return process.terminationStatus == 0 ? box.data : nil
    }
}
