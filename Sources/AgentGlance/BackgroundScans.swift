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
}
