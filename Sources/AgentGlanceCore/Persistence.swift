import Darwin
import Foundation

/// The rows survive quitting, crashing and relaunching Agent Glance. They are only thrown away
/// when the Mac restarts (the saved boot time no longer matches) or when you close a row.
public enum Persistence {
    public static var defaultURL: URL { Paths.supportDir.appendingPathComponent("sessions.json") }

    public struct Snapshot: Codable, Sendable, Equatable {
        public var bootTime: Double
        public var sessions: [Session]
        /// Cloud sessions closed by hand, with the activity time they were closed at.
        public var dismissedCloud: [String: Date]
        /// When cloud sessions were first followed since this boot.
        public var cloudSince: Date?

        public init(bootTime: Double, sessions: [Session], dismissedCloud: [String: Date], cloudSince: Date? = nil) {
            self.bootTime = bootTime
            self.sessions = sessions
            self.dismissedCloud = dismissedCloud
            self.cloudSince = cloudSince
        }
    }

    /// When this Mac last booted, in seconds since 1970.
    public static func bootTime() -> Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    }

    public static func save(_ snapshot: Snapshot, to url: URL = defaultURL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The saved rows, or nil when there are none or they are from before the last restart.
    public static func load(from url: URL = defaultURL, bootTime: Double = bootTime()) -> Snapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let snapshot = try? decoder.decode(Snapshot.self, from: data),
              abs(snapshot.bootTime - bootTime) < 2 else { return nil }
        return snapshot
    }
}
