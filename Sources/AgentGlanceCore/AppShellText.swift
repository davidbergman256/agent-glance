import Foundation

/// The health line under each source in the menu: whether its hooks are in place and whether
/// any event has arrived through them.
public enum SourceHealth {
    public static let needsRepair = "Hooks need repair — click to fix"

    /// Nil for a source that is off. `hooksCurrent` is ignored for cloud, which has no hooks;
    /// its line is the cloud poller's problem, if any.
    public static func subtitle(source: Source, enabled: Bool, hooksCurrent: Bool, lastEventAt: Date?,
                                cloudProblem: String? = nil, followingCodexLogs: Bool = false, now: Date = Date()) -> String? {
        guard enabled else { return nil }
        if source == .cloud { return cloudProblem }
        guard hooksCurrent else { return needsRepair }
        if source == .codex && followingCodexLogs && lastEventAt == nil { return "Following local session logs" }
        guard let lastEventAt else {
            return source == .codex ? "No events yet — approve the hooks in Codex" : "No events yet"
        }
        return "Last event \(age(since: lastEventAt, now: now))"
    }

    /// "just now", "3 min ago", "2 h ago", "4 d ago".
    public static func age(since date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60)) min ago"
        case ..<86_400: return "\(Int(seconds / 3600)) h ago"
        default: return "\(Int(seconds / 86_400)) d ago"
        }
    }
}

/// What the open list says when it has no rows.
public enum EmptyState: Equatable, Sendable {
    /// No source is connected: offer to connect.
    case notConnected
    /// Connected, nothing to show yet. `codexHint`: Codex is on but no event ever came, which
    /// usually means its hooks are waiting to be trusted.
    case waiting(message: String, codexHint: String?)

    public static let codexHint = "No Codex events yet: approve Agent Glance's hooks in Codex when it asks."

    public static func of(enabled: Set<Source>, consentRecorded: Bool, codexHasEvents: Bool) -> EmptyState {
        guard consentRecorded, !enabled.isEmpty else { return .notConnected }
        let local = enabled.contains(.claude) || enabled.contains(.cloud)
        let message = switch (local, enabled.contains(.codex)) {
        case (true, true): "New Claude Code and Codex sessions will appear here."
        case (true, false): "New Claude Code sessions will appear here."
        default: "New Codex sessions will appear here."
        }
        return .waiting(message: message, codexHint: enabled.contains(.codex) && !codexHasEvents ? codexHint : nil)
    }
}

/// A second copy of the app was opened while this one runs (it posts a notification and quits,
/// see main.swift). Only a different build is worth a word: the same one just shows the panel.
public enum SecondLaunch {
    public static let notificationName = "com.agentglance.app.secondLaunch"
    public static let versionKey = "version"

    public static func notice(otherPath: String?, otherVersion: String?, ownPath: String, ownVersion: String?) -> String? {
        let sameVersion = otherVersion == ownVersion
        let samePath = otherPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            == URL(fileURLWithPath: ownPath).standardizedFileURL.path
        guard !(sameVersion && samePath) else { return nil }
        // Only a well-formed version is repeated: anyone can post this notification.
        if let v = otherVersion.flatMap(AppVersion.init) {
            return "Another copy (v\(v)) was opened. Quit this one to switch."
        }
        return "Another copy was opened. Quit this one to switch."
    }
}

/// The text "Copy Debug Info" puts on the clipboard, for bug reports. It holds the app's own
/// state only: never a token, a session title, a working directory, a prompt, or a path under
/// the user's home (written with `~`).
public struct DebugInfo: Sendable {
    public struct SourceLine: Sendable {
        public var source: Source
        public var enabled: Bool
        /// Nil for cloud (no hooks).
        public var hooksCurrent: Bool?
        public var lastEventAt: Date?
        public init(source: Source, enabled: Bool, hooksCurrent: Bool?, lastEventAt: Date?) {
            self.source = source
            self.enabled = enabled
            self.hooksCurrent = hooksCurrent
            self.lastEventAt = lastEventAt
        }
    }

    public var version = "?"
    public var build = "?"
    public var commit = ""
    public var bundlePath = ""
    public var home = NSHomeDirectory()
    public var macOS = ProcessInfo.processInfo.operatingSystemVersionString
    public var arch = DebugInfo.machineArchitecture
    public var sources: [SourceLine] = []
    public var socketBound = false
    public var accessibility = ""
    public var microphone = ""
    /// Preference name and value, e.g. ("showUsageLimits", "true").
    public var settings: [(String, String)] = []
    public var privateAPIAllowed = false
    public var keychainPaused = false
    /// Provider name and `UsageFailure.message`.
    public var usageFailures: [(String, String)] = []
    public var cloudProblem: String?
    public var sessionCount = 0
    public var now = Date()

    public init() {}

    public var text: String {
        var lines = [
            "Agent Glance \(version) (build \(build)\(commit.isEmpty ? "" : ", \(commit)"))",
            "macOS \(macOS), \(arch)",
            "App: \(Self.tilde(bundlePath, home: home))",
            "Translocated: \(AppLocation.isTranslocated(bundlePath: bundlePath)), in Applications: \(AppLocation.isInApplications(bundlePath: bundlePath, home: home))",
            "Hook socket bound: \(socketBound)",
            "Accessibility: \(accessibility)",
            "Microphone: \(microphone)",
            "Private glass APIs: \(privateAPIAllowed ? "on" : "off")",
            "Keychain paused: \(keychainPaused)",
            "Rows: \(sessionCount)",
        ]
        for s in sources {
            var parts = [s.enabled ? "on" : "off"]
            if let current = s.hooksCurrent { parts.append(current ? "hooks current" : "hooks need repair") }
            if s.source != .cloud {
                parts.append(s.lastEventAt.map { "last event \(SourceHealth.age(since: $0, now: now))" } ?? "no events")
            }
            lines.append("Source \(s.source.rawValue): \(parts.joined(separator: ", "))")
        }
        for (name, value) in settings { lines.append("Setting \(name): \(value)") }
        for (name, message) in usageFailures { lines.append("Usage \(name): last refresh failed: \(message)") }
        if let cloudProblem { lines.append("Cloud: \(cloudProblem)") }
        return lines.joined(separator: "\n")
    }

    /// `path` with the home folder written as `~`, so the user's name stays out of the report.
    public static func tilde(_ path: String, home: String) -> String {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    public static var machineArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }
}
