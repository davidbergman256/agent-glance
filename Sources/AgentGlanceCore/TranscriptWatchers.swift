import Foundation

/// Watches a Claude transcript while its row is working, red or yellow, to catch a denied
/// permission or a turn stopped with Esc (no hook fires for either). Uses kqueue file events,
/// so it costs nothing until the file changes, and reads the file off the main thread.
@MainActor
public final class TranscriptWatchers {
    /// Called on the main actor with the session and when the interrupt was written (nil when
    /// the entry has no timestamp).
    public typealias OnInterrupted = @MainActor @Sendable (SessionKey, Date?) -> Void

    private var watches: [SessionKey: (path: String, source: DispatchSourceFileSystemObject)] = [:]
    private let queue = DispatchQueue(label: "agentglance.transcripts", qos: .utility)

    public init() {}

    public var watchedKeys: Set<SessionKey> { Set(watches.keys) }

    public func sync(_ sessions: [Session], onInterrupted: @escaping OnInterrupted) {
        var wanted: [SessionKey: String] = [:]
        for s in sessions where s.key.source == .claude && s.state.isActive {
            if let path = s.transcriptPath { wanted[s.key] = path }
        }
        // Stop watching finished rows, and files a session moved away from.
        for (key, watch) in watches where wanted[key] != watch.path {
            watch.source.cancel()
            watches[key] = nil
        }
        for (key, path) in wanted where watches[key] == nil {
            guard let source = Self.watch(path: path, key: key, queue: queue, onInterrupted: onInterrupted) else { continue }
            watches[key] = (path, source)
        }
    }

    public func stopAll() {
        for watch in watches.values { watch.source.cancel() }
        watches = [:]
    }

    /// Built outside the main actor on purpose: the handlers run on `queue`, and closures
    /// formed in a main-actor method would inherit its isolation and trap there.
    nonisolated private static func watch(path: String, key: SessionKey, queue: DispatchQueue,
                                          onInterrupted: @escaping OnInterrupted) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend], queue: queue)
        let url = URL(fileURLWithPath: path)
        source.setEventHandler {
            guard let tail = TranscriptSignals.readTail(url),
                  let at = TranscriptSignals.interruption(tail: tail) else { return }
            Task { @MainActor in onInterrupted(key, at.date) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }
}
