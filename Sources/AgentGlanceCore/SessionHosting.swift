import Darwin
import Foundation

/// What happened when a session was brought forward, and the one honest sentence to show for it.
/// A notice never says an app opened when nothing did, and never claims the exact session when
/// only its app (or the terminal it runs in) could be brought forward.
public enum FocusOutcome: Equatable, Sendable {
    /// The session itself is in front, checked.
    case verified
    /// An exact link to the session was opened in `app`; there is no way to check what it shows.
    case opened(app: String)
    /// `app` is in front, but which session it shows couldn't be confirmed.
    case unconfirmed(app: String)
    /// The terminal or editor the session runs in (`app`) is in front; which tab or pane can't be chosen.
    case host(app: String)
    /// The session's process is running, but under nothing Agent Glance can bring forward
    /// (tmux, ssh, a window server it can't see), or its process isn't known.
    case hostNotFound
    /// The session's process has ended and no app holds the session.
    case ended

    /// For a click on the row: nil when there is nothing worth saying.
    public var notice: String? {
        switch self {
        case .verified, .opened: nil
        case .unconfirmed(let app): "Opened \(app), but couldn't confirm the session."
        case .host(let app): "Opened \(app); Agent Glance can't pick the tab."
        case .hostNotFound: "This session runs in a terminal Agent Glance can't find."
        case .ended: "This session has ended, and Agent Glance can't find where it ran."
        }
    }

    /// For dictated text that was copied instead of typed because the session couldn't be verified.
    /// Nil only for `.verified`, where `DeliveryPlan` decides.
    public func copiedNotice(title: String) -> String? {
        switch self {
        case .verified: nil
        case .opened(let app): "Opened it in \(app). Text copied: paste it there."
        case .unconfirmed: "Couldn't reach \(title). Text copied."
        case .host(let app): "Opened \(app); Agent Glance can't pick the tab. Text copied: paste it there."
        case .hostNotFound: "This session runs in a terminal Agent Glance can't find. Text copied."
        case .ended: "This session has ended. Text copied."
        }
    }
}

/// How to bring a local (Claude Code or Codex) session forward.
public enum FocusRoute: Equatable, Sendable {
    /// Open the session's link in its desktop app, then check it is the one showing.
    case deepLink
    /// Bring forward the app the session's process runs under: a terminal or editor, or the
    /// agent's own app when there is no link to the session.
    case activateHost
    /// Nothing can be opened; the outcome says why.
    case nothing(FocusOutcome)

    /// The GUI app found above the session's process.
    public enum Host: Equatable, Sendable {
        /// The agent's own desktop app (Claude, Codex).
        case agentApp
        /// Anything else: Terminal, iTerm2, Ghostty, VS Code, Cursor…
        case other
    }

    public enum Process: Equatable, Sendable {
        case running, ended, unknown
    }

    /// - Parameters:
    ///   - hasDeepLink: there is a link to this exact session (Codex always; Claude only when
    ///     the Claude app keeps a record of the session).
    ///   - appInstalled: the agent's desktop app is installed.
    ///   - host: the first regular app above the session's live process, if any.
    ///
    /// A session whose live process sits in a terminal or editor goes there even when its app
    /// could show it: that is where the person is working, and where typed text belongs.
    public static func choose(hasDeepLink: Bool, appInstalled: Bool, host: Host?, process: Process) -> FocusRoute {
        if host == .other { return .activateHost }
        if hasDeepLink && appInstalled { return .deepLink }
        if host == .agentApp { return .activateHost }
        return .nothing(process == .ended ? .ended : .hostNotFound)
    }
}

/// Walks a process's ancestry. Used to find the terminal or editor a CLI session runs in.
public enum ProcessAncestry {
    /// The first of `pid` and its ancestors that `accept` takes. Stops at launchd (pid 1), on a
    /// loop, when a parent can't be read, or after `limit` steps.
    public static func first(from pid: Int32, limit: Int = 32, parent: (Int32) -> Int32?,
                             where accept: (Int32) -> Bool) -> Int32? {
        var seen = Set<Int32>()
        var current = pid
        for _ in 0..<limit {
            guard current > 1, seen.insert(current).inserted else { return nil }
            if accept(current) { return current }
            guard let up = parent(current) else { return nil }
            current = up
        }
        return nil
    }

    /// A process's parent, or nil when there is no such process. Read with `sysctl`
    /// (`KERN_PROC_PID`), which, unlike `proc_pidinfo`, also reads processes owned by root
    /// such as the `login` a Terminal tab runs its shell under.
    public static func parent(of pid: Int32) -> Int32? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return info.kp_eproc.e_ppid
    }
}
