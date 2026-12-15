import AgentGlanceCore
import Foundation
import os

/// Asks GitHub whether a newer release is out: automatically at most once a day while "Check
/// for updates automatically" is on (the first time about a minute after launch), and whenever
/// the user picks "Check for Updates…". It only reads the public release list: no login, no
/// cookies or cache (an ephemeral session), nothing about the user sent beyond the app version
/// in the User-Agent. Installing stays manual: a newer release shows a menu item that opens its
/// page.
@MainActor
final class UpdateChecker {
    /// The newer release found by the last check, if any.
    private(set) var available: GitHubRelease?
    /// Called when a check finds a newer release.
    var onFound: (GitHubRelease) -> Void = { _ in }

    let current = AppVersion(bundle: .main)
    private var loop: Task<Void, Never>?
    private static let log = Logger(subsystem: "com.agentglance.app", category: "updates")
    /// How often the automatic loop looks at whether a day has passed (cheap: no request).
    static let wakeInterval: TimeInterval = 60 * 60

    /// `AGRepository` from Info.plist; the project's own repository for a `swift run` build.
    static var repository: GitHubRepository? {
        GitHubRepository(Bundle.main.object(forInfoDictionaryKey: "AGRepository") as? String ?? "davidbergman256/agent-glance")
    }

    /// (Re)starts or stops the automatic checks to match the setting and the first-run answer.
    func scheduleAutomatic() {
        stop()
        guard AppSettings.consentRecorded, AppSettings.checkForUpdates, current != nil else { return }
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(UpdateSchedule.launchDelay))
            while !Task.isCancelled {
                guard AppSettings.checkForUpdates else { return }
                if UpdateSchedule.delay(lastCheck: AppSettings.lastUpdateCheck, now: Date()) == 0 {
                    _ = await self?.check()
                }
                try? await Task.sleep(for: .seconds(Self.wakeInterval))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// One check, now. The time is recorded whenever GitHub answered, so an error page doesn't
    /// turn into a request every hour; no connection at all is tried again an hour later.
    func check() async -> UpdateCheckResult {
        guard let current else { return .failed("this build has no version number") }
        guard let repo = Self.repository else { return .failed("this build names no repository") }
        var request = URLRequest(url: repo.latestReleaseAPI, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AgentGlance/\(current)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let result: UpdateCheckResult
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppSettings.lastUpdateCheck = Date()
            if status == 200, let release = GitHubRelease(json: data) {
                result = .compare(current: current, latest: release)
            } else {
                result = status == 200 ? .failed("no published release found") : .failure(status: status)
            }
        } catch {
            Self.log.error("Update check failed: \(error.localizedDescription, privacy: .public)")
            return .failure(status: 0)
        }
        switch result {
        case .available(let release):
            available = release
            onFound(release)
        case .upToDate:
            available = nil
        case .failed(let why):
            Self.log.error("Update check failed: \(why, privacy: .public)")
        }
        return result
    }
}
