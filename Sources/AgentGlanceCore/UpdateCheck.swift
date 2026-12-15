import Foundation

/// The GitHub repository the app comes from (`owner/name`, Info.plist `AGRepository`), and the
/// few addresses built from it. Anything that isn't a plain `owner/name` is refused, so a
/// tampered plist can't point the app's links or update check elsewhere.
public struct GitHubRepository: Equatable, Sendable, CustomStringConvertible {
    public let owner: String
    public let name: String

    public init?(_ string: String) {
        let parts = string.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        for part in parts {
            guard !part.isEmpty, part.count <= 100, part.allSatisfy(allowed.contains), part != ".", part != ".." else { return nil }
        }
        owner = String(parts[0])
        name = String(parts[1])
    }

    public var description: String { "\(owner)/\(name)" }
    public var page: URL { URL(string: "https://github.com/\(owner)/\(name)")! }
    public var newIssue: URL { URL(string: "https://github.com/\(owner)/\(name)/issues/new")! }
    public var latestReleaseAPI: URL { URL(string: "https://api.github.com/repos/\(owner)/\(name)/releases/latest")! }
}

/// What GitHub's `releases/latest` answer says, reduced to what the update check needs.
public struct GitHubRelease: Equatable, Sendable {
    public let version: AppVersion
    /// The release's page, where the download is. Only ever a github.com https address.
    public let page: URL

    private struct Body: Decodable {
        let tag_name: String
        let html_url: String
        let draft: Bool?
        let prerelease: Bool?
    }

    /// Nil when the body isn't a usable published release: unreadable, a draft or pre-release,
    /// a tag that isn't a version, or a page that isn't on github.com.
    public init?(json data: Data) {
        guard let body = try? JSONDecoder().decode(Body.self, from: data),
              body.draft != true, body.prerelease != true,
              let version = AppVersion(body.tag_name),
              let page = URL(string: body.html_url), page.scheme == "https", page.host == "github.com"
        else { return nil }
        self.version = version
        self.page = page
    }

    public init(version: AppVersion, page: URL) {
        self.version = version
        self.page = page
    }
}

/// The outcome of one update check, and what to tell the user about it.
public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(current: AppVersion)
    case available(GitHubRelease)
    /// No usable answer (offline, an HTTP error, no published release, an unreadable body).
    case failed(String)

    public static func compare(current: AppVersion, latest: GitHubRelease) -> UpdateCheckResult {
        // A pre-release is older than the release of the same number (`1.2.3-beta.1` < `1.2.3`).
        let newer = latest.version > current
            || (latest.version == current && current.isPrerelease && !latest.version.isPrerelease)
        return newer ? .available(latest) : .upToDate(current: current)
    }

    /// The panel notice after a check the user asked for.
    public var notice: String {
        switch self {
        case .upToDate(let current): "You're up to date (v\(current))."
        case .available(let release): "Agent Glance \(release.version) is available: see the menu."
        case .failed(let why): "Couldn't check for updates: \(why)."
        }
    }

    /// The menu item shown while a newer release exists.
    public static func menuTitle(_ release: GitHubRelease) -> String {
        "Update available: Agent Glance \(release.version)…"
    }

    /// Why an HTTP answer without a release body failed, in words for the notice.
    public static func failure(status: Int) -> UpdateCheckResult {
        switch status {
        case 0: .failed("no connection")
        case 404: .failed("no published release found")
        case 403, 429: .failed("GitHub is rate limiting, try again later")
        default: .failed("GitHub answered HTTP \(status)")
        }
    }
}

/// When to ask GitHub: at most once a day, the first time about a minute after launch so the
/// check never competes with startup.
public enum UpdateSchedule {
    public static let interval: TimeInterval = 24 * 60 * 60
    public static let launchDelay: TimeInterval = 60

    /// How long from `now` until the next automatic check is due (0: now).
    public static func delay(lastCheck: Date?, now: Date) -> TimeInterval {
        guard let lastCheck, lastCheck <= now else { return 0 }  // a clock set back: due now
        return max(0, interval - now.timeIntervalSince(lastCheck))
    }

    /// The first check after launch: never sooner than `launchDelay`.
    public static func firstDelay(lastCheck: Date?, now: Date) -> TimeInterval {
        max(launchDelay, delay(lastCheck: lastCheck, now: now))
    }
}
