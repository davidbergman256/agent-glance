import Darwin
import Foundation

public enum Paths {
    /// `~/Library/Application Support/AgentGlance`, created on first access.
    public static var supportDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentGlance", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The Unix socket `agent-glance-hook` writes to.
    public static var socket: URL { supportDir.appendingPathComponent("events.sock") }

    /// The last plan usage fetched per provider, shown at launch until a fresh fetch lands.
    public static var usageCache: URL { supportDir.appendingPathComponent("usage.json") }
}

/// One Agent Glance at a time: a second copy (say a dev build next to the installed app)
/// would take over the hook socket and leave the first one's rows frozen.
public enum SingleInstance {
    nonisolated(unsafe) private static var lockFD: Int32 = -1

    /// Takes the lock for this process's lifetime; false when another copy holds it.
    public static func claim(_ url: URL = Paths.supportDir.appendingPathComponent("instance.lock")) -> Bool {
        let fd = open(url.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return true }  // can't tell: don't refuse to run
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }
}
