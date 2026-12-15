import Darwin
import Foundation

/// Keeps a copy of the bundled `agent-glance-hook` at a path that never changes
/// (`~/Library/Application Support/AgentGlance/bin/agent-glance-hook`), and the hooks point
/// there. A hook pointing into the app bundle broke whenever the app was moved, updated,
/// trashed or launched translocated (Gatekeeper runs a downloaded app from a random read-only
/// path), and every new path made Codex ask to trust the hooks again.
public enum HookHelper {
    public static let fileName = "agent-glance-hook"

    /// Gatekeeper's mark on downloaded files. A quarantined helper could be blocked when the
    /// agent runs it, with nobody there to answer a dialog.
    static let quarantineAttribute = "com.apple.quarantine"

    /// Copies `source` to `directory/agent-glance-hook` and returns the installed URL. Does
    /// nothing to the bytes when they already match, so a running agent is never handed a
    /// half-written file and an unchanged build doesn't churn the file. A changed helper is
    /// written fresh to a temp file beside the destination and renamed over it (atomic), not
    /// copied with `copyItem`, which would carry the bundle's quarantine attribute along.
    @discardableResult
    public static func install(from source: URL, into directory: URL = Paths.helperDir) throws -> URL {
        let fm = FileManager.default
        let destination = directory.appendingPathComponent(fileName)
        let data = try Data(contentsOf: source)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if (try? Data(contentsOf: destination)) != data {
            let temp = directory.appendingPathComponent(".\(fileName).\(UUID().uuidString).tmp")
            do {
                try data.write(to: temp, options: .withoutOverwriting)
                try makeRunnable(temp)
                guard rename(temp.path, destination.path) == 0 else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
                }
            } catch {
                try? fm.removeItem(at: temp)
                throw error
            }
        }
        // Even when the bytes match, put right a mode or quarantine mark someone else left.
        try makeRunnable(destination)
        return destination
    }

    /// 0755 and no quarantine attribute.
    static func makeRunnable(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        removexattr(url.path, quarantineAttribute, XATTR_NOFOLLOW)  // ENOATTR when absent: fine
    }
}
