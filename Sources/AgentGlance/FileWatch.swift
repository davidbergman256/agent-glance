import CoreServices
import Foundation

/// Calls `onChange` (on the main queue) with the changed paths within ~0.1 s of any file
/// changing under `paths`.
/// Uses FSEvents, so it costs nothing while nothing changes. Only paths that exist when it is
/// created are watched (`watchedPaths`); the owner recreates it when a missing one appears.
@MainActor
final class FileWatch {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor ([String]) -> Void
    /// The paths actually watched: those of `paths` that existed at creation.
    let watchedPaths: [String]

    /// Those of `paths` that exist now.
    static func existing(_ paths: [String]) -> [String] {
        paths.filter { FileManager.default.fileExists(atPath: $0) }
    }

    init(paths: [String], latency: TimeInterval = 0.1, onChange: @escaping @MainActor ([String]) -> Void) {
        self.onChange = onChange
        let existing = Self.existing(paths)
        watchedPaths = existing
        guard !existing.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let watch = Unmanaged<FileWatch>.fromOpaque(info).takeUnretainedValue()
            let changed = (Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String]) ?? []
            MainActor.assumeIsolated { watch.onChange(changed) }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, existing as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes))
        else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
