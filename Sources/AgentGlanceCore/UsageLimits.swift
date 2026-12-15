import Foundation

/// One rate-limit window, e.g. the 5-hour session limit at 13%.
public struct UsageWindow: Sendable, Equatable, Codable {
    public var label: String
    public var percent: Double
    public var resetsAt: Date?
    public init(label: String, percent: Double, resetsAt: Date?) {
        self.label = label
        self.percent = percent
        self.resetsAt = resetsAt
    }
}

public extension UsageWindow {
    /// Usage as of `now`: once the window's reset time has passed it starts over at 0, even
    /// if the last fetch (or the cached copy from before a relaunch) still says otherwise.
    func percent(at now: Date) -> Double {
        if let reset = resetsAt, reset <= now { return 0 }
        return percent
    }

    /// The limit is used up: the API reports 100% (or a hair under, rounded).
    func isExhausted(at now: Date) -> Bool { percent(at: now) >= 99.5 }
}

/// A provider's limits as last fetched.
public struct ProviderUsage: Sendable, Equatable, Codable {
    public var source: Source
    public var windows: [UsageWindow]
    public var fetchedAt: Date
    public init(source: Source, windows: [UsageWindow], fetchedAt: Date) {
        self.source = source
        self.windows = windows
        self.fetchedAt = fetchedAt
    }
}

public enum UsageLimits {
    /// Reads the cached usage written by `save`; empty when missing or unreadable. Providers
    /// are read one by one, so one entry that can't be read (say, a source from a newer build)
    /// doesn't take the others with it.
    public static func loadCache(from url: URL) -> [ProviderUsage] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return ((try? decoder.decode([Lenient<ProviderUsage>].self, from: data)) ?? []).compactMap(\.value)
    }

    public static func saveCache(_ usage: [ProviderUsage], to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(usage) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The fastest either provider is asked: Claude's endpoint is rate limited per account
    /// (Claude Code reads it too), so once a minute at most.
    public static let minInterval: TimeInterval = 60
    /// After a client error that asking again won't fix (a 404 because the endpoint moved, a
    /// 400 because it wants something new), ask only every half hour instead of every minute.
    public static let clientErrorBackoff: TimeInterval = 1800

    /// How long to wait before asking a provider again after it answered `status` (0: no
    /// answer at all, such as offline). `rateLimitedInARow` counts 429s including this one.
    /// A refused login (401/403) is tried again at the normal pace: the tool that owns the
    /// login renews it on its own, and the next poll reads the new one.
    public static func nextAttemptDelay(status: Int, rateLimitedInARow: Int = 1, retryAfter: TimeInterval? = nil) -> TimeInterval {
        switch status {
        case 429: backoff(failures: rateLimitedInARow, retryAfter: retryAfter)
        case 401, 403: minInterval
        case 400..<500: max(clientErrorBackoff, retryAfter ?? 0)
        default: minInterval
        }
    }

    /// How long to wait before asking Claude again after `failures` rate-limited (429)
    /// answers in a row: 2, 4, 8, 16 minutes, then 30 at most. A Retry-After the server
    /// sends wins when it is longer.
    public static func backoff(failures: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        let base = min(120 * pow(2, Double(max(failures, 1) - 1)), 1800)
        return max(base, retryAfter ?? 0)
    }

    /// Claude's subscription usage (`GET /api/oauth/usage`, the endpoint Claude Code's
    /// `/usage` reads): the 5-hour session, the week, and any per-model weekly limit.
    public static let claudeURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// Codex's ChatGPT-plan usage (what Codex's `/status` reads).
    public static let codexURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    public static func parseClaude(_ data: Data) -> [UsageWindow]? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let limits = obj["limits"] as? [[String: Any]], !limits.isEmpty {
            let windows = limits.compactMap { l -> UsageWindow? in
                guard let pct = (l["percent_precise"] as? NSNumber ?? l["percent"] as? NSNumber)?.doubleValue else { return nil }
                return UsageWindow(label: claudeLabel(l), percent: pct, resetsAt: (l["resets_at"] as? String).flatMap(ISODate.parse))
            }
            if !windows.isEmpty { return windows }
        }
        // Older shape: named windows with `utilization`.
        let named: [(String, String)] = [("five_hour", "5h"), ("seven_day", "Week"), ("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")]
        let windows = named.compactMap { key, label -> UsageWindow? in
            guard let w = obj[key] as? [String: Any], let pct = (w["utilization"] as? NSNumber)?.doubleValue else { return nil }
            return UsageWindow(label: label, percent: pct, resetsAt: (w["resets_at"] as? String).flatMap(ISODate.parse))
        }
        return windows.isEmpty ? nil : windows
    }

    static func claudeLabel(_ l: [String: Any]) -> String {
        let scope = l["scope"] as? [String: Any]
        let model = (scope?["model"] as? [String: Any])?["display_name"] as? String
        let surface = (scope?["surface"] as? [String: Any])?["display_name"] as? String ?? scope?["surface"] as? String
        if let named = model ?? surface, !named.isEmpty { return named }
        switch l["kind"] as? String {
        case "session": return "5h"
        case "weekly_all": return "Week"
        default: return (l["group"] as? String).map { $0 == "weekly" ? "Week" : $0.capitalized } ?? "Limit"
        }
    }

    public static func parseCodex(_ data: Data) -> [UsageWindow]? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let limit = obj["rate_limit"] as? [String: Any] else { return nil }
        let windows = ["primary_window", "secondary_window"].compactMap { key -> UsageWindow? in
            guard let w = limit[key] as? [String: Any], let pct = (w["used_percent"] as? NSNumber)?.doubleValue else { return nil }
            let seconds = (w["limit_window_seconds"] as? NSNumber)?.doubleValue
            let reset = (w["reset_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return UsageWindow(label: windowLabel(seconds: seconds, fallback: key == "primary_window" ? "5h" : "Week"),
                               percent: pct, resetsAt: reset)
        }
        return windows.isEmpty ? nil : windows
    }

    /// Codex writes its limits into each session log (`"rate_limits":{"primary":…}`) after a
    /// turn: used when the live request fails. Returns the last ones in `text`.
    public static func parseCodexLog(_ text: String) -> [UsageWindow]? {
        for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let limits = findRateLimits(obj) else { continue }
            let windows = ["primary", "secondary"].compactMap { key -> UsageWindow? in
                guard let w = limits[key] as? [String: Any], let pct = (w["used_percent"] as? NSNumber)?.doubleValue else { return nil }
                let minutes = (w["window_minutes"] as? NSNumber)?.doubleValue
                let reset = (w["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                return UsageWindow(label: windowLabel(seconds: minutes.map { $0 * 60 }, fallback: key == "primary" ? "5h" : "Week"),
                                   percent: pct, resetsAt: reset)
            }
            if !windows.isEmpty { return windows }
        }
        return nil
    }

    static func findRateLimits(_ value: Any) -> [String: Any]? {
        if let d = value as? [String: Any] {
            if let r = d["rate_limits"] as? [String: Any] { return r }
            for v in d.values { if let r = findRateLimits(v) { return r } }
        } else if let a = value as? [Any] {
            for v in a { if let r = findRateLimits(v) { return r } }
        }
        return nil
    }

    static func windowLabel(seconds: Double?, fallback: String) -> String {
        guard let s = seconds, s > 0 else { return fallback }
        if abs(s - 604_800) < 3600 { return "Week" }
        if s >= 86_400 { return "\(Int((s / 86_400).rounded()))d" }
        return "\(Int((s / 3600).rounded()))h"
    }

    /// "4:49 AM" today, "Sat 8:59 AM" within a week, else a date.
    public static func resetText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if date.timeIntervalSince(now) < 6 * 86_400 {
            return date.formatted(.dateTime.weekday(.abbreviated)) + " " + time
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// How long until a used-up limit resets, short enough for the footer: "42m",
    /// "3h 12m", or just the weekday ("Sun") when it is a day or more away.
    public static func countdownText(to date: Date, now: Date = Date(), calendar: Calendar = .current,
                                     locale: Locale = .current) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "now" }
        if seconds >= 86_400 {
            let f = DateFormatter()
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.locale = locale
            f.setLocalizedDateFormatFromTemplate("EEE")
            return f.string(from: date)
        }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "\(minutes)m" }
        let (h, m) = (minutes / 60, minutes % 60)
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }
}

/// Why a provider's usage couldn't be refreshed the last time it was asked. Shown in the
/// meters' hover text; it never carries a token or a response body.
public enum UsageFailure: Sendable, Equatable {
    /// No login for the provider was found on this Mac.
    case noLogin
    /// The keychain wouldn't hand out the claude CLI's login (denied, locked, or the prompt
    /// was cancelled), and nothing else was found. The keychain isn't asked again until the
    /// user retries, so a dialog doesn't come back every minute.
    case keychainUnavailable
    /// The server answered with this HTTP status.
    case http(Int)
    /// A 200 whose body isn't the shape this version knows.
    case unrecognizedResponse
    /// No answer at all (offline, timed out, a refused redirect).
    case offline

    /// The failure for an HTTP answer that wasn't usable data.
    public init(status: Int) {
        self = status == 0 ? .offline : status == 200 ? .unrecognizedResponse : .http(status)
    }

    public var message: String {
        switch self {
        case .noLogin: "no login found on this Mac"
        case .keychainUnavailable: "the keychain didn't allow reading the Claude login"
        case .http(let code) where code == 401 || code == 403: "login refused (HTTP \(code))"
        case .http(429): "rate limited (HTTP 429), retrying later"
        case .http(let code): "HTTP \(code)"
        case .unrecognizedResponse: "unrecognized response"
        case .offline: "no connection"
        }
    }

    /// The line added to a meter's hover text.
    public var hoverText: String { "Last refresh failed: \(message)" }
}

/// What `security find-generic-password` said. Exit status 44 is `errSecItemNotFound` (no
/// such login: normal, ask again next time). 128 (`errSecUserCanceled`) and 51
/// (`errSecAuthFailed`) mean the user cancelled or denied the keychain prompt, and asking again
/// would only bring the prompt back. Anything else (the keychain locked after wake, a slow
/// system) may pass on its own.
public enum KeychainAnswer: Sendable, Equatable {
    case found
    case notFound
    /// The user cancelled or denied the prompt.
    case refused
    /// Any other failure, which may be temporary.
    case failed

    public static let notFoundStatus: Int32 = 44
    public static let userCanceledStatus: Int32 = 128
    public static let authFailedStatus: Int32 = 51

    /// `exitStatus` nil: `security` couldn't be run, or didn't finish in time, which counts as
    /// a temporary failure.
    public init(exitStatus: Int32?) {
        switch exitStatus {
        case 0: self = .found
        case Self.notFoundStatus: self = .notFound
        case Self.userCanceledStatus, Self.authFailedStatus: self = .refused
        default: self = .failed
        }
    }
}

/// Stops reading the keychain after the user cancelled or denied its prompt, until the user
/// asks to retry. Any other failure pauses reads for `temporaryPause` only, so the login is
/// tried again on its own.
public struct KeychainBackoff: Sendable, Equatable {
    public static let temporaryPause: TimeInterval = 20 * 60

    public private(set) var refused = false
    public private(set) var pausedUntil: Date?
    public init() {}

    public func isPaused(at now: Date) -> Bool {
        if refused { return true }
        guard let pausedUntil else { return false }
        return now < pausedUntil
    }

    public var paused: Bool { isPaused(at: Date()) }

    public mutating func record(_ answer: KeychainAnswer, at now: Date = Date()) {
        switch answer {
        case .found, .notFound: pausedUntil = nil
        case .refused: refused = true
        case .failed: pausedUntil = now.addingTimeInterval(Self.temporaryPause)
        }
    }

    public mutating func reset() {
        refused = false
        pausedUntil = nil
    }
}

/// Requests that carry a login (an `Authorization` bearer token) follow a redirect only to the
/// same host over https, so a redirect can never hand the token to another server.
public enum RedirectPolicy {
    public static func allows(from original: URL?, to target: URL?, carriesToken: Bool) -> Bool {
        guard carriesToken else { return true }
        guard let from = original?.host()?.lowercased(), let to = target?.host()?.lowercased(),
              target?.scheme?.lowercased() == "https" else { return false }
        return from == to
    }
}
