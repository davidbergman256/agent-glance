import Darwin
import Foundation

/// Background work a Claude Code session started and hasn't heard back from: `Bash` with
/// `run_in_background` (or moved to the background on timeout) and async subagents. Claude
/// Code writes a `<task-notification>` naming the task's id when one finishes, fails or is
/// stopped, so the ones without a notification are still running.
public enum BackgroundTasks {
    /// What one transcript has shown so far.
    public struct Scan: Sendable, Equatable {
        /// Running task id → when it was launched.
        public var running: [String: Date] = [:]
        /// Which of the ids are async subagents (the rest are background commands).
        public var agents: Set<String> = []
        /// Ids that finished (kept so a notification seen before its launch line still counts).
        public var finished: Set<String> = []
        /// Bytes of the transcript already read (always at a line boundary).
        public var offset: UInt64 = 0
        public init() {}
    }

    /// Reads the lines appended since `scan.offset` and updates the scan.
    public static func update(_ scan: inout Scan, path: String) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < scan.offset { scan = Scan() }  // rewritten or truncated: start over
        guard size > scan.offset else { return }
        try? handle.seek(toOffset: scan.offset)
        guard let data = try? handle.readToEnd(), let lastNewline = data.lastIndex(of: 0x0A) else { return }
        let complete = data[data.startIndex...lastNewline]
        scan.offset += UInt64(complete.count)
        for line in complete.split(separator: 0x0A) { apply(line: Data(line), to: &scan) }
    }

    static let launchMarkers = [Data(#""backgroundTaskId""#.utf8), Data(#""async_launched""#.utf8)]
    static let notificationMarker = Data("<task-notification>".utf8)

    /// One transcript line: a launch (from the structured tool result, never from text the
    /// session printed) or a completion notice.
    public static func apply(line: Data, to scan: inout Scan) {
        let isLaunch = launchMarkers.contains { line.range(of: $0) != nil }
        let isNotice = line.range(of: notificationMarker) != nil
        guard isLaunch || isNotice,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if isLaunch, obj["type"] as? String == "user", let result = obj["toolUseResult"] as? [String: Any] {
            let id = result["backgroundTaskId"] as? String
                ?? (result["status"] as? String == "async_launched" ? result["agentId"] as? String : nil)
            if let id, !scan.finished.contains(id) {
                scan.running[id] = (obj["timestamp"] as? String).flatMap(parseDate) ?? Date()
                if result["backgroundTaskId"] == nil { scan.agents.insert(id) }
            }
        }
        if isNotice {
            for id in strings(in: obj).flatMap(notifiedIds) {
                scan.running[id] = nil
                scan.finished.insert(id)
            }
        }
    }

    /// Every string value in a decoded JSON object (notices sit at different depths in
    /// queue entries, attachments and user messages).
    static func strings(in value: Any) -> [String] {
        switch value {
        case let s as String: return s.contains("<task-id>") ? [s] : []
        case let d as [String: Any]: return d.values.flatMap(strings)
        case let a as [Any]: return a.flatMap(strings)
        default: return []
        }
    }

    static func notifiedIds(in text: String) -> [String] {
        var ids: [String] = []
        var rest = text[...]
        while let open = rest.range(of: "<task-id>"), let close = rest[open.upperBound...].range(of: "</task-id>") {
            ids.append(String(rest[open.upperBound..<close.lowerBound]))
            rest = rest[close.upperBound...]
        }
        return ids
    }

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    /// Tasks still running: launched after the session's current process started (a task from
    /// an earlier process died with it) and with no completion notice. With no live process
    /// for the session, nothing is running.
    public static func running(_ scan: Scan, processStartedAt: Date?) -> Int {
        let c = counts(scan, processStartedAt: processStartedAt)
        return c.agents + c.commands
    }

    /// The same, split into async subagents and background commands.
    public static func counts(_ scan: Scan, processStartedAt: Date?) -> (agents: Int, commands: Int) {
        guard let started = processStartedAt else { return (0, 0) }
        let live = scan.running.filter { $0.value >= started.addingTimeInterval(-2) }.keys
        let agents = live.filter { scan.agents.contains($0) }.count
        return (agents, live.count - agents)
    }
}

/// When each Claude Code session's process started, keyed by session id (found as
/// `--session-id=<id>` or `--resume=<id>` in the process arguments) and, for processes the
/// Claude app starts ahead of time and hands a session later (no id in their arguments), by
/// the app's own session id (`local_…`, from `CLAUDE_CODE_HOST_SESSION_ID` in their
/// environment), which the app's session record maps to the session id.
public enum SessionProcesses {
    /// Reads the process table directly (no `ps`): only processes named `claude` have their
    /// arguments read.
    public static func startTimes(processName: String = "claude") -> [String: Date] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [:] }
        var out: [String: Date] = [:]
        var name = [CChar](repeating: 0, count: 64)
        for pid in pids.prefix(Int(n)) where pid > 0 {
            guard proc_name(pid, &name, UInt32(name.count)) > 0,
                  String(cString: name) == processName,
                  let args = arguments(pid) else { continue }
            let ids = [sessionId(inArguments: args), hostSessionId(inArguments: args)].compactMap { $0 }
            guard !ids.isEmpty else { continue }
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { continue }
            let start = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1e6)
            for id in ids { out[id] = max(out[id] ?? .distantPast, start) }  // newest process for the id
        }
        return out
    }

    /// The raw argument area of a process (`KERN_PROCARGS2`).
    static func arguments(_ pid: pid_t) -> Data? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = Data(count: size)
        let ok = buf.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) } == 0
        return ok ? buf.prefix(size) : nil
    }

    /// `--session-id` first: a forked session's process has `--resume=<parent> --fork-session
    /// --session-id=<its own id>`.
    static let flags = ["--session-id=", "--session-id\0", "--resume=", "--resume\0"].map { Data($0.utf8) }

    /// A variable's value from a process's environment (it follows the arguments in
    /// `KERN_PROCARGS2`).
    public static func environmentValue(_ name: String, inArguments args: Data) -> String? {
        guard let r = args.range(of: Data(("\0" + name + "=").utf8)) else { return nil }
        let value = args[r.upperBound...].prefix { $0 != 0 }
        return value.isEmpty ? nil : String(data: value, encoding: .utf8)
    }

    /// One environment variable of every process named `processName`, newest process first,
    /// without repeats. The Claude app hands the Claude Code processes it runs a current login
    /// this way (`CLAUDE_CODE_OAUTH_TOKEN`).
    public static func environmentValues(_ name: String, processName: String = "claude") -> [String] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [] }
        var found: [(Date, String)] = []
        var procName = [CChar](repeating: 0, count: 64)
        for pid in pids.prefix(Int(n)) where pid > 0 {
            guard proc_name(pid, &procName, UInt32(procName.count)) > 0, String(cString: procName) == processName,
                  let args = arguments(pid), let value = environmentValue(name, inArguments: args) else { continue }
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { continue }
            found.append((Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)), value))
        }
        var seen = Set<String>()
        return found.sorted { $0.0 > $1.0 }.map(\.1).filter { seen.insert($0).inserted }
    }

    /// The Claude app's id for the session a process serves (`local_<uuid>`), from its environment.
    public static func hostSessionId(inArguments args: Data) -> String? {
        guard let id = environmentValue("CLAUDE_CODE_HOST_SESSION_ID", inArguments: args),
              id.hasPrefix("local_"), id.count < 100 else { return nil }
        return id
    }

    /// The session id after `--resume`/`--session-id` (as `--flag=<id>` or `--flag <id>`).
    public static func sessionId(inArguments args: Data) -> String? {
        for flag in flags {
            guard let r = args.range(of: flag) else { continue }
            let idBytes = args[r.upperBound...].prefix(36)
            guard idBytes.count == 36, let id = String(data: idBytes, encoding: .utf8),
                  UUID(uuidString: id) != nil else { continue }
            return id.lowercased()
        }
        return nil
    }

    /// For `ps -o etime=,command=` output (kept for tests and debugging).
    public static func parse(_ ps: String, now: Date) -> [String: Date] {
        var out: [String: Date] = [:]
        for line in ps.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "),
                  let elapsed = seconds(etime: String(trimmed[..<space])) else { continue }
            let args = Data(trimmed[space...].replacingOccurrences(of: " ", with: "\0").utf8)
            guard let id = sessionId(inArguments: args) else { continue }
            out[id] = max(out[id] ?? .distantPast, now.addingTimeInterval(-elapsed))
        }
        return out
    }

    /// `ps` elapsed time: `[[dd-]hh:]mm:ss`.
    static func seconds(etime: String) -> TimeInterval? {
        var days = 0.0, rest = etime
        if let dash = etime.firstIndex(of: "-") {
            guard let d = Double(etime[..<dash]) else { return nil }
            days = d
            rest = String(etime[etime.index(after: dash)...])
        }
        let parts = rest.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return days * 86400 + parts.reduce(0) { $0 * 60 + $1! }
    }
}
