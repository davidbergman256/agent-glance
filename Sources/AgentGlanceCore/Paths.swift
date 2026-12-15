import Darwin
import Foundation

public enum Paths {
    /// `~/Library/Application Support/AgentGlance`, created on access and kept private to the
    /// user (0700): it holds the event socket any local process could otherwise write fake
    /// events to, the saved rows with session titles, and the hook helper the agents run.
    public static var supportDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentGlance", isDirectory: true)
        ensurePrivateDirectory(dir)
        return dir
    }

    /// Creates `dir` as 0700, or tightens it to 0700 when it exists with group or other access
    /// (earlier versions created it with the default 0755). Best effort: a failure here must
    /// not stop the app, and the next access tries again.
    static func ensurePrivateDirectory(_ dir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let mode = (try? fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue,
              mode & 0o077 != 0 else { return }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    /// Where the hook helper is installed: a path that never changes, so the hook command in
    /// the agents' settings survives the app being moved, updated or translocated.
    public static var helperDir: URL { supportDir.appendingPathComponent("bin", isDirectory: true) }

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
