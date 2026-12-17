import AgentGlanceCore
import Foundation

/// Background-task scans per session, shared with the detached sweep.
final class BackgroundScans: @unchecked Sendable {
    private let lock = NSLock()
    private var scans: [SessionKey: (path: String, scan: BackgroundTasks.Scan)] = [:]

    /// Reads what was appended to the transcript since the last call and returns the scan.
    func update(key: SessionKey, path: String) -> BackgroundTasks.Scan {
        var scan = lock.withLock { scans[key].flatMap { $0.path == path ? $0.scan : nil } } ?? BackgroundTasks.Scan()
        BackgroundTasks.update(&scan, path: path)
        lock.withLock { scans[key] = (path, scan) }
        return scan
    }

    func remove(_ key: SessionKey) {
        lock.withLock { scans[key] = nil }
    }

    private var processes: (at: Date, starts: [String: Date])?
    /// Session process start times, re-read at most every 4 s: they only change when a
    /// session's process starts or exits, and a stale answer just delays that by seconds.
    func processStarts(now: Date = Date()) -> [String: Date] {
        if let p = lock.withLock({ processes }), now.timeIntervalSince(p.at) < 4 { return p.starts }
        let starts = SessionProcesses.startTimes()
        lock.withLock { processes = (now, starts) }
        return starts
    }
}
