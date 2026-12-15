import Foundation

/// Where the running app sits, to warn when it isn't somewhere it can stay. An app opened
/// straight from Downloads (or a disk image) is translocated by Gatekeeper: run from a
/// random read-only path that changes every launch, so Launch at login and the privacy
/// grants don't stick to it.
public enum AppLocation {
    /// Gatekeeper's translocation mount, `/private/var/folders/…/AppTranslocation/<uuid>/d/…`.
    public static func isTranslocated(bundlePath: String) -> Bool {
        bundlePath.contains("/AppTranslocation/")
    }

    /// Inside `/Applications` or `~/Applications`, subfolders included. Compared on standardized
    /// paths, and case-insensitively as the default APFS volume is.
    public static func isInApplications(bundlePath: String, home: String = NSHomeDirectory()) -> Bool {
        let path = standardized(bundlePath).lowercased()
        let roots = ["/Applications", standardized(home) + "/Applications"].map { standardized($0).lowercased() + "/" }
        return roots.contains { path.hasPrefix($0) && path.count > $0.count }
    }

    /// True when the move-to-Applications alert should be shown at launch.
    public static func shouldSuggestMove(bundlePath: String, home: String = NSHomeDirectory()) -> Bool {
        isTranslocated(bundlePath: bundlePath) || !isInApplications(bundlePath: bundlePath, home: home)
    }

    static func standardized(_ path: String) -> String {
        var p = URL(fileURLWithPath: path).standardizedFileURL.path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }
}
