import Foundation

/// What to tell people when a permission is missing. macOS keeps a grant per signed build, so
/// one that shows as on in System Settings can still be stale after an update: removing the
/// app from the list and adding it again is the fix that works.
public enum PermissionHelp {
    public static let accessibility =
        "Allow Agent Glance in System Settings → Privacy & Security → Accessibility. If it's already on, remove it (−) and add it again."
}

/// Gate for the undocumented system calls the app makes for its look (Liquid Glass's glossy
/// preset, the window-server blur) and for its cursor. They were tested on macOS 26 only, so
/// any other major version gets the public API, as does anyone who sets `plainGlass`
/// (`defaults write com.agentglance.app plainGlass -bool true`).
public enum PrivateAPIPolicy {
    public static let testedMajorVersion = 26
    public static let plainGlassKey = "plainGlass"

    public static func allowed(osMajorVersion: Int, plainGlass: Bool) -> Bool {
        osMajorVersion == testedMajorVersion && !plainGlass
    }

    /// For this Mac and the user's defaults.
    public static var allowedHere: Bool {
        allowed(osMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                plainGlass: UserDefaults.standard.bool(forKey: plainGlassKey))
    }
}
