import Darwin
import Foundation

/// Background work a Claude Code session started and hasn't heard back from: `Bash` with
/// `run_in_background` (or moved to the background on timeout), async subagents and Workflow
/// runs. Claude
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

    /// A transcript seen for the first time is read from at most this far before its end
    /// (some reach hundreds of MB), in pieces of `chunk`, so memory stays small.
    public static let firstReadLimit: UInt64 = 32 << 20
    public static let chunk = 4 << 20

    /// Reads the lines appended since `scan.offset` and updates the scan.
    public static func update(_ scan: inout Scan, path: String, firstReadLimit: UInt64 = firstReadLimit, chunk: Int = chunk) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < scan.offset { scan = Scan() }  // rewritten or truncated: start over
        // Starting mid-file: skip to the first whole line.
        var midLine = false
        if scan.offset == 0, size > firstReadLimit {
            scan.offset = size - firstReadLimit
            midLine = true
        }
        while scan.offset < size {
            try? handle.seek(toOffset: scan.offset)
            guard let data = try? handle.read(upToCount: chunk), !data.isEmpty else { return }
            if midLine {
                // Move to just past the line's end, then read on from there.
                if let newline = data.firstIndex(of: 0x0A) {
                    scan.offset += UInt64(newline - data.startIndex + 1)
                    midLine = false
                } else {
                    scan.offset += UInt64(data.count)
                }
                continue
            }
            guard let lastNewline = data.lastIndex(of: 0x0A) else {
                if scan.offset + UInt64(data.count) >= size { return }  // the last line is still being written
                scan.offset += UInt64(data.count)  // one line longer than a whole chunk: skip it
                midLine = true
                continue
            }
            let complete = data[data.startIndex...lastNewline]
            scan.offset += UInt64(complete.count)
            for line in complete.split(separator: 0x0A) { apply(line: Data(line), to: &scan) }
        }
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
            // Async subagents name their `agentId`; a Workflow run (many subagents, one
            // completion notice) names only its `taskId`.
            let async = result["status"] as? String == "async_launched"
            let id = result["backgroundTaskId"] as? String
                ?? (async ? (result["agentId"] as? String ?? result["taskId"] as? String) : nil)
            if let id, !scan.finished.contains(id) {
                scan.running[id] = (obj["timestamp"] as? String).flatMap(ISODate.parse) ?? Date()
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


    /// Tasks still running, split into async subagents and background commands: launched
    /// after the session's current process started (a task from an earlier process died with
    /// it) and with no completion notice. With no live process for the session, nothing is.
    public static func counts(_ scan: Scan, processStartedAt: Date?) -> (agents: Int, commands: Int) {
        guard let started = processStartedAt else { return (0, 0) }
        let live = scan.running.filter { $0.value >= started.addingTimeInterval(-2) }.keys
        let agents = live.filter { scan.agents.contains($0) }.count
        return (agents, live.count - agents)
    }
}

/// One process's argument area as the kernel hands it out (`KERN_PROCARGS2`): a native
/// `int argc`, the executable path, NUL padding up to the next word, the `argc` argument
/// strings, then the environment (`NAME=value` strings, ending at an empty one). Parsing the
/// layout, rather than searching the raw bytes, keeps an argument that happens to contain
/// `NAME=` from being read as an environment variable, and the other way round: a login
/// token is only ever taken from the environment. Only the environment variables a caller
/// names are kept; the rest (other logins among them) are dropped while parsing.
public struct ProcessArguments: Sendable, Equatable {
    public var executablePath: String
    public var arguments: [String]
    /// The kept `NAME=value` entries, in the order the process has them.
    public var environment: [String]

    public init(executablePath: String, arguments: [String], environment: [String]) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
    }

    /// Nil when the buffer is too short for its own `argc` or ends inside the arguments (the
    /// kernel truncates nothing, so that means it isn't a `KERN_PROCARGS2` buffer). Keeps only
    /// the environment variables in `keepingEnvironment` (none by default).
    public init?(procargs2 data: Data, keepingEnvironment names: Set<String> = []) {
        let bytes = [UInt8](data)
        let header = MemoryLayout<Int32>.size
        guard bytes.count >= header else { return nil }
        let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // A real process has a handful of arguments; anything absurd is a misread buffer.
        guard argc >= 0, argc <= bytes.count else { return nil }
        var i = header
        /// The NUL-terminated string at `i` (to the buffer's end if unterminated), moving past it.
        func string() -> String {
            let end = bytes[i...].firstIndex(of: 0) ?? bytes.count
            defer { i = min(end + 1, bytes.count) }
            return String(decoding: bytes[i..<end], as: UTF8.self)
        }
        executablePath = string()
        while i < bytes.count, bytes[i] == 0 { i += 1 }  // padding after the path
        var arguments: [String] = []
        for _ in 0..<argc {
            guard i < bytes.count else { return nil }
            arguments.append(string())
        }
        self.arguments = arguments
        let wanted = names.map { Array(($0 + "=").utf8) }
        var environment: [String] = []
        while i < bytes.count, bytes[i] != 0 {
            // Matched on the bytes, so an entry that isn't kept never becomes a string.
            let end = bytes[i...].firstIndex(of: 0) ?? bytes.count
            let entry = bytes[i..<end]
            if wanted.contains(where: { entry.starts(with: $0) }) {
                environment.append(String(decoding: entry, as: UTF8.self))
            }
            i = min(end + 1, bytes.count)
        }
        self.environment = environment
    }

    /// A variable's value from the environment block only (never from the arguments).
    public func environmentValue(_ name: String) -> String? {
        let prefix = name + "="
        guard let entry = environment.first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let value = String(entry.dropFirst(prefix.count))
        return value.isEmpty ? nil : value
    }
}

/// When each Claude Code session's process started, keyed by session id (found as
/// `--session-id=<id>` or `--resume=<id>` in the process arguments) and, for processes the
/// Claude app starts ahead of time and hands a session later (no id in their arguments), by
/// the app's own session id (`local_…`, from `CLAUDE_CODE_HOST_SESSION_ID` in their
/// environment), which the app's session record maps to the session id.
public enum SessionProcesses {
    /// Every process named `processName` with its parsed argument area (`KERN_PROCARGS2`)
    /// and start time, keeping only the environment variables in `keepingEnvironment`. Reads
    /// the process table directly (no `ps`); only matching processes have their arguments read.
    static func processes(named processName: String,
                          keepingEnvironment names: Set<String>) -> [(args: ProcessArguments, start: Date)] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [] }
        var out: [(ProcessArguments, Date)] = []
        let wanted = Array(processName.utf8)
        var name = [UInt8](repeating: 0, count: 64)
        for pid in pids.prefix(Int(n)) where pid > 0 {
            let length = Int(proc_name(pid, &name, UInt32(name.count)))
            guard length == wanted.count, name.prefix(length).elementsEqual(wanted),
                  let args = arguments(pid, keepingEnvironment: names) else { continue }
            guard let start = startTime(pid: pid) else { continue }
            out.append((args, start))
        }
        return out
    }

    /// When a process started, or nil when there is no such process.
    public static func startTime(pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1e6)
    }

    /// Session id (and Claude app session id) → when its newest process started.
    public static func startTimes(processName: String = "claude") -> [String: Date] {
        var out: [String: Date] = [:]
        for p in processes(named: processName, keepingEnvironment: [hostSessionVariable]) {
            for id in [sessionId(in: p.args), hostSessionId(in: p.args)].compactMap({ $0 }) {
                out[id] = max(out[id] ?? .distantPast, p.start)
            }
        }
        return out
    }

    /// Start times keyed by session id only. A process is found by the session id in its
    /// arguments or, for one the Claude app started ahead of time, by the app session
    /// (`local_…`) whose record names the session it runs (`cliSessionId`).
    public static func bySession(_ starts: [String: Date], cliSessionId: (String) -> String?) -> [String: Date] {
        var out = starts.filter { !$0.key.hasPrefix("local_") }
        for (host, start) in starts where host.hasPrefix("local_") {
            guard let cli = cliSessionId(host) else { continue }
            out[cli] = max(out[cli] ?? .distantPast, start)
        }
        return out
    }

    /// A process's argument area (`KERN_PROCARGS2`), parsed, keeping only the environment
    /// variables in `keepingEnvironment`.
    static func arguments(_ pid: pid_t, keepingEnvironment names: Set<String> = []) -> ProcessArguments? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = Data(count: size)
        let ok = buf.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) } == 0
        return ok ? ProcessArguments(procargs2: buf.prefix(size), keepingEnvironment: names) : nil
    }

    /// `--session-id` first: a forked session's process has `--resume=<parent> --fork-session
    /// --session-id=<its own id>`.
    static let flags = ["--session-id", "--resume"]

    /// One environment variable of every process named `processName`, newest process first,
    /// without repeats. The Claude app hands the Claude Code processes it runs a current login
    /// this way (`CLAUDE_CODE_OAUTH_TOKEN`). Callers that read logins must only do so with the
    /// user's consent.
    public static func environmentValues(_ name: String, processName: String = "claude") -> [String] {
        var seen = Set<String>()
        return processes(named: processName, keepingEnvironment: [name]).sorted { $0.start > $1.start }
            .compactMap { $0.args.environmentValue(name) }
            .filter { seen.insert($0).inserted }
    }

    static let hostSessionVariable = "CLAUDE_CODE_HOST_SESSION_ID"

    /// The Claude app's id for the session a process serves (`local_<uuid>`), from its
    /// environment (parsed keeping `hostSessionVariable`).
    public static func hostSessionId(in args: ProcessArguments) -> String? {
        guard let id = args.environmentValue(hostSessionVariable),
              id.hasPrefix("local_"), id.count < 100 else { return nil }
        return id
    }

    /// The session id after `--session-id`/`--resume` in the arguments (as `--flag=<id>` or
    /// `--flag <id>`).
    public static func sessionId(in args: ProcessArguments) -> String? {
        let argv = args.arguments
        for flag in flags {
            for (i, arg) in argv.enumerated() {
                let value: String
                if arg.hasPrefix(flag + "=") {
                    value = String(arg.dropFirst(flag.count + 1))
                } else if arg == flag, i + 1 < argv.count {
                    value = argv[i + 1]
                } else {
                    continue
                }
                let id = String(value.prefix(36))
                guard id.count == 36, UUID(uuidString: id) != nil else { continue }
                return id.lowercased()
            }
        }
        return nil
    }
}
