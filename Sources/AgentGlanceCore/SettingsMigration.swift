import Foundation

/// The preference keys the app keeps in its defaults domain, named in one place so the
/// migration below and the app read the same ones.
public enum SettingsKeys {
    /// Set once the first-run question about connecting the agents has been answered.
    public static let hooksConsentAsked = "hooksConsentAsked"
    /// Which version of that question was answered (absent: never, or only the old one).
    public static let consentVersion = "consentVersion"
    public static let showUsageLimits = "showUsageLimits"
    public static let checkForUpdates = "checkForUpdates"
    public static let keyboardShortcuts = "keyboardShortcuts"
    /// When the update check last got an answer from GitHub (a Date).
    public static let lastUpdateCheck = "lastUpdateCheck"
    /// Whether the move-to-Applications alert was turned off ("Don't ask again").
    public static let skipMoveAlert = "skipMoveAlert"

    public static func source(_ source: Source) -> String { "source.\(source.rawValue)" }
    /// When the source's last hook event arrived (a Date, saved at most once a minute).
    public static func lastEvent(_ source: Source) -> String { "lastEvent.\(source.rawValue)" }
}

/// Brings preferences written by an older version up to date, so an update never changes what
/// an existing install does, while a fresh install starts with every network feature off.
///
/// Before consent version 1 the first-run question only covered the hooks, and the usage
/// meters and cloud sessions (every source defaulted to on) were simply on. Version 1 asks about
/// each of those and the update check, and their defaults became off. An install that had
/// answered the old question keeps what it had: the absent keys are written with their old
/// effective value (on, and the update check is on for them too), and the consent counts as
/// recorded.
public enum SettingsMigration {
    public static let currentConsentVersion = 1

    /// Returns true when it migrated something.
    @discardableResult
    public static func run(_ defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: SettingsKeys.consentVersion) == nil,
              defaults.bool(forKey: SettingsKeys.hooksConsentAsked) else { return false }
        let pinned = [SettingsKeys.showUsageLimits, SettingsKeys.checkForUpdates] + Source.allCases.map(SettingsKeys.source)
        for key in pinned where defaults.object(forKey: key) == nil {
            defaults.set(true, forKey: key)
        }
        defaults.set(currentConsentVersion, forKey: SettingsKeys.consentVersion)
        return true
    }

    /// True once the current first-run question (or an older install's answer, migrated) has
    /// been answered: until then nothing credentialed may run.
    public static func consentRecorded(_ defaults: UserDefaults) -> Bool {
        defaults.integer(forKey: SettingsKeys.consentVersion) >= currentConsentVersion
    }
}
