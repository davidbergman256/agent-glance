import AgentGlanceCore
import Foundation
import Synchronization

/// Follows Claude Code sessions running in the cloud (claude.ai/code, the Claude app's cloud
/// sessions) by listing them from the Claude Code API: every second while one is working or
/// waiting, every 10 s otherwise (one request is ~140 ms and ~20 KB). Failures back off up to a
/// minute, a 429's Retry-After is honored, and an endpoint that keeps answering 404/410 stops
/// the polling (see `CloudPollSchedule`).
///
/// It signs in read-only with a login Claude already keeps current (see `Credentials`) and
/// never renews or writes one itself. Nothing is read or asked before `start()`, which the app
/// calls only once the user has agreed to follow cloud sessions. Codex Cloud tasks are followed
/// the same way by a second poller with a `CodexCloudClient`.
@MainActor
final class CloudPoller {
    private var loop: Task<Void, Never>?
    private let client: any CloudListing
    private let busyInterval: TimeInterval
    private let goneMessage: String
    /// Polls faster while a cloud session is working or waiting.
    var busy: () -> Bool = { false }
    var onSessions: ([CloudSession]) -> Void = { _ in }
    var onProblem: (String?) -> Void = { _ in }

    private var schedule: CloudPollSchedule

    init(client: any CloudListing = CloudClient(), busyInterval: TimeInterval = CloudPollSchedule.busyInterval,
         goneMessage: String = CloudPollSchedule.unavailableMessage) {
        self.client = client
        self.busyInterval = busyInterval
        self.goneMessage = goneMessage
        schedule = CloudPollSchedule(busyInterval: busyInterval)
    }

    var isRunning: Bool { loop != nil }

    func start() {
        guard loop == nil else { return }
        schedule = CloudPollSchedule(busyInterval: busyInterval)
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                guard !Task.isCancelled else { return }
                if self.schedule.givenUp {
                    // Leave the problem showing; `start()` again (cloud off and on) retries.
                    self.loop = nil
                    return
                }
                try? await Task.sleep(for: .seconds(self.schedule.nextDelay(busy: self.busy())))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        schedule = CloudPollSchedule(busyInterval: busyInterval)
        onProblem(nil)
        // Drop the login held in memory: turning cloud off withdraws the consent to use it.
        Task { [client] in await client.forget() }
    }

    private func pollOnce() async {
        switch await client.list() {
        case .success(let sessions):
            guard !Task.isCancelled else { return }
            schedule.recordSuccess()
            onProblem(nil)
            onSessions(sessions)
        case .failure(let problem):
            guard !Task.isCancelled else { return }
            // Keep the rows as they are; just say why they may be stale.
            schedule.recordFailure(status: problem.status, retryAfter: problem.retryAfter)
            onProblem(schedule.givenUp ? goneMessage : problem.message)
        }
    }
}

struct CloudProblem: Error {
    let message: String
    /// The HTTP status, when the server answered.
    var status: Int?
    var retryAfter: TimeInterval?
}

/// Lists one provider's cloud sessions.
protocol CloudListing: Actor {
    func list() async -> Result<[CloudSession], CloudProblem>
    /// Drops anything held from the login.
    func forget()
}

actor CloudClient: CloudListing {
    /// The login that worked last, and the account's organization (read from `~/.claude.json`
    /// once, not on every poll).
    private var token: String?
    private var org: String?
    private let session = TokenRedirectGuard.session()
    /// Bumped by `forget()`, so a poll that was in flight when it ran doesn't keep its login.
    private var generation = 0

    /// Forgets the login and organization, so nothing is kept once cloud following is off.
    func forget() {
        generation += 1
        token = nil
        org = nil
        agentCounts = [:]
    }

    func list() async -> Result<[CloudSession], CloudProblem> {
        let started = generation
        if org == nil { org = Credentials.organizationId() }
        guard let org else {
            return .failure(CloudProblem(message: "Claude cloud: no Claude organization in ~/.claude.json"))
        }
        let attempt = await Credentials.firstAccepted(remembered: token, attempt: { await self.fetch(token: $0, org: org) },
                                                      refused: { if case .failure(.unauthorized) = $0 { true } else { false } })
        guard generation == started, !Task.isCancelled else { return .failure(CloudProblem(message: "Cloud polling stopped")) }
        switch attempt {
        case .noLogin(let keychainPaused):
            token = nil
            self.org = nil  // maybe signed in to another account since
            return .failure(CloudProblem(message: keychainPaused
                ? "Claude cloud: the keychain didn't allow reading the Claude login"
                : "Claude cloud: no current Claude login (open the Claude app, or run `claude`)"))
        case .refused:
            token = nil
            self.org = nil
            return .failure(CloudProblem(message: "Claude cloud: login refused", status: 401))
        case .accepted(let result, let login):
            if generation == started, !Task.isCancelled { token = login }
            switch result {
            case .success(let rows): return .success(await withAgentCounts(rows, token: login, org: org))
            case .failure(.unauthorized): return .failure(CloudProblem(message: "Claude cloud: login refused", status: 401))
            case .failure(.http(let code)): return .failure(CloudProblem(message: "Claude cloud: HTTP \(code)", status: code))
            case .failure(.unrecognized): return .failure(CloudProblem(message: "Claude cloud: unrecognized response", status: 200))
            case .failure(.offline): return .failure(CloudProblem(message: "Claude cloud: offline"))
            case .failure(.rateLimited(let after)):
                return .failure(CloudProblem(message: "Claude cloud: rate limited, retrying", status: 429, retryAfter: after))
            }
        }
    }

    /// Subagent counts per working session and when each was read: re-read at most every
    /// `agentsRefresh`, so a busy session costs one small extra request every few seconds.
    private var agentCounts: [String: (at: Date, agents: Int?)] = [:]
    static let agentsRefresh: TimeInterval = 5

    /// Adds how many subagents each working session runs (from its newest events). A failed
    /// read keeps the last count; sessions no longer working are forgotten.
    private func withAgentCounts(_ rows: [CloudSession], token: String, org: String) async -> [CloudSession] {
        let working = Set(rows.filter { $0.state == .working && !$0.archived }.map(\.id))
        agentCounts = agentCounts.filter { working.contains($0.key) }
        var out = rows
        let started = generation
        for i in out.indices where working.contains(out[i].id) {
            guard generation == started, !Task.isCancelled else { break }
            let id = out[i].id
            if let cached = agentCounts[id], Date().timeIntervalSince(cached.at) < Self.agentsRefresh {
                out[i].agents = cached.agents
                continue
            }
            let fresh = await fetchAgents(sessionId: id, token: token, org: org)
            guard generation == started, !Task.isCancelled else { break }
            let agents = fresh ?? agentCounts[id]?.agents
            agentCounts[id] = (Date(), agents)
            out[i].agents = agents
        }
        return out
    }

    private func fetchAgents(sessionId: String, token: String, org: String) async -> Int? {
        guard let url = CloudTasks.eventsURL(sessionId: sessionId) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue(org, forHTTPHeaderField: "x-organization-uuid")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return CloudTasks.runningAgents(eventsPage: data)
    }

    private enum FetchError: Error { case unauthorized, rateLimited(TimeInterval?), http(Int), unrecognized, offline }

    private func fetch(token: String, org: String) async -> Result<[CloudSession], FetchError> {
        var request = URLRequest(url: CloudSessions.listURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue(org, forHTTPHeaderField: "x-organization-uuid")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, response) = try? await session.data(for: request) else { return .failure(.offline) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 401, 403: return .failure(.unauthorized)
        case 429:
            let after = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            return .failure(.rateLimited(after))
        case 200:
            guard let rows = CloudSessions.parse(data) else { return .failure(.unrecognized) }
            return .success(rows)
        default:
            return .failure(.http(code))
        }
    }
}

/// The URLSession every request carrying a login goes through. Its delegate refuses a redirect
/// to any other host (or off https) for a request with an `Authorization` header, so the token
/// can't be forwarded somewhere else; the refused redirect comes back as its 3xx answer.
final class TokenRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: TokenRedirectGuard(), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        let original = task.originalRequest
        let carriesToken = original?.value(forHTTPHeaderField: "Authorization") != nil
            || request.value(forHTTPHeaderField: "Authorization") != nil
        return RedirectPolicy.allows(from: original?.url ?? response.url, to: request.url, carriesToken: carriesToken) ? request : nil
    }
}

/// The logins this app may borrow, read-only: the claude CLI's (keychain, through `security`,
/// the same way the CLI reads it, so macOS doesn't ask for keychain access) and the one the
/// Claude app hands the Claude Code processes it runs. Only called once the user has agreed to
/// usage meters or cloud sessions. Tokens are never logged or written anywhere.
enum Credentials {
    struct Token: Equatable, Sendable { let token: String; let expiresAt: Date?
        var expired: Bool { expiresAt.map { $0 < Date().addingTimeInterval(120) } ?? false }
    }

    /// The result of trying the logins in turn.
    enum Attempt<T> {
        /// An answer that wasn't a refusal, with the login that got it.
        case accepted(T, login: String)
        /// Every login found was refused; the last refusal.
        case refused(T)
        /// No login to try. `keychainPaused`: the keychain failed earlier and isn't asked.
        case noLogin(keychainPaused: Bool)
    }

    /// Runs `attempt` with the login that worked last; only when that one is refused (or there
    /// is none yet) reads the others (keychain, process table) and tries them in turn.
    static func firstAccepted<T>(remembered: String?, isolation: isolated (any Actor)? = #isolation,
                                 attempt: (String) async -> T, refused: (T) -> Bool) async -> Attempt<T> {
        var lastRefusal: T?
        if let remembered {
            let result = await attempt(remembered)
            if !refused(result) { return .accepted(result, login: remembered) }
            lastRefusal = result
        }
        guard !Task.isCancelled else { return .noLogin(keychainPaused: keychainPaused) }
        for login in await candidates().prefix(4) where login.token != remembered {
            guard !Task.isCancelled else { break }
            let result = await attempt(login.token)
            if !refused(result) { return .accepted(result, login: login.token) }
            lastRefusal = result
        }
        if let lastRefusal { return .refused(lastRefusal) }
        return .noLogin(keychainPaused: keychainPaused)
    }

    /// Every usable login, best first. The CLI's keychain login is only kept fresh while the
    /// CLI itself is used; the Claude app renews its own and passes it to each Claude Code
    /// process it starts (`CLAUDE_CODE_OAUTH_TOKEN`, taken only from the environment block),
    /// so the newest such process has a current one.
    static func candidates() async -> [Token] {
        var tokens: [Token] = []
        if let cli = await keychain(), !cli.expired { tokens.append(cli) }
        guard !Task.isCancelled else { return [] }
        for value in SessionProcesses.environmentValues("CLAUDE_CODE_OAUTH_TOKEN") where !tokens.contains(where: { $0.token == value }) {
            tokens.append(Token(token: value, expiresAt: nil))
        }
        return tokens
    }

    // MARK: Keychain

    private static let keychainState = Mutex(KeychainBackoff())

    /// The keychain refused (prompt denied or cancelled), or failed in another way within the
    /// last `KeychainBackoff.temporaryPause`, and isn't being asked.
    static var keychainPaused: Bool { keychainState.withLock { $0.paused } }

    /// Lets the keychain be asked again after a failure. Wired to the user's explicit retry
    /// (turning usage limits back on, or a menu action).
    static func resetKeychainBackoff() { keychainState.withLock { $0.reset() } }

    static func keychain() async -> Token? {
        guard !keychainPaused else { return nil }
        let result = await Shell.run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"], timeout: 10)
        let answer = KeychainAnswer(exitStatus: result?.status)
        keychainState.withLock { $0.record(answer) }
        guard answer == .found, let out = result?.output,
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
}

enum Shell {
    private final class Box: @unchecked Sendable { var data = Data() }

    struct Result: Sendable {
        let status: Int32
        let output: Data
    }

    /// Runs a program and returns its exit status and standard output, or nil if it couldn't
    /// start or timed out. The wait happens on a GCD thread, never on Swift's cooperative pool
    /// (a keychain prompt can keep `security` waiting for the whole timeout).
    static func run(_ path: String, _ args: [String], timeout: TimeInterval) async -> Result? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runBlocking(path, args, timeout: timeout))
            }
        }
    }

    private static func runBlocking(_ path: String, _ args: [String], timeout: TimeInterval) -> Result? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        let box = Box()
        let reading = DispatchGroup()
        reading.enter()
        DispatchQueue.global(qos: .utility).async {
            box.data = out.fileHandleForReading.readDataToEndOfFile()
            reading.leave()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        _ = reading.wait(timeout: .now() + 2)
        return Result(status: process.terminationStatus, output: box.data)
    }
}
