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
        guard let started = processStartedAt else { return 0 }
        return scan.running.values.filter { $0 >= started.addingTimeInterval(-2) }.count
    }
}

/// When each Claude Code session's process started, keyed by session id (found as
/// `--resume=<id>` or `--session-id=<id>` in the process arguments).
public enum SessionProcesses {
    public static func startTimes(now: Date = Date()) -> [String: Date] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axww", "-o", "etime=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return parse(String(decoding: data, as: UTF8.self), now: now)
    }

    public static func parse(_ ps: String, now: Date) -> [String: Date] {
        var out: [String: Date] = [:]
        for line in ps.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "),
                  let elapsed = seconds(etime: String(trimmed[..<space])) else { continue }
            let command = trimmed[space...]
            for flag in ["--resume=", "--session-id=", "--resume ", "--session-id "] {
                guard let r = command.range(of: flag) else { continue }
                let id = String(command[r.upperBound...].prefix(36))
                guard id.count == 36 else { continue }
                let start = now.addingTimeInterval(-elapsed)
                out[id] = max(out[id] ?? .distantPast, start)  // newest process for the id
            }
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
