import AgentGlanceCore
import Foundation
import Observation
import os

/// Owns the session table, the socket server and the cloud poller, keeps titles fresh, and
/// saves the table so rows survive relaunches until the Mac restarts.
@Observable @MainActor
final class AppModel {
    let store = SessionStore()
    /// One-line notice shown in the panel (for example after a failed delivery).
    var notice: String?
    /// The notice came from somewhere other than the panel (the menu, launch): the list opens
    /// while it shows, so it is seen even in compact view.
    var noticeRevealed = false
    /// The first-run question has been answered (see `AppSettings.consentRecorded`).
    var consentRecorded = AppSettings.consentRecorded
    /// "Show usage limits": the meters, and the logins and requests behind them.
    private(set) var showUsageLimits = AppSettings.showUsageLimits
    /// Whether any Codex event ever arrived (else its hooks may still await trust in Codex).
    var codexHasEvents = AppSettings.lastEvent(.codex) != nil
    /// Whether the hook socket is listening (for Copy Debug Info).
    private(set) var serverBound = false
    /// Why cloud sessions can't be listed right now, if they can't.
    /// Why each provider's cloud rows may be stale.
    var cloudProblems: [Source: String] = [:]
    /// Both, for the menu and the debug info.
    var cloudProblem: String? {
        let lines = [Source.cloud, .codexCloud].compactMap { cloudProblems[$0] }
        return lines.isEmpty ? nil : lines.joined(separator: " · ")
    }
    var enabledSources: Set<Source> = Set(Source.choices.filter { AppSettings.isEnabled($0) })
    /// When true the panel rests as the pill and expands on hover; when false the list stays open.
    var compactView = AppSettings.compactView
    /// The open list's width, dragged by its right edge (height always fits every session).
    var listWidth = CGFloat(AppSettings.listWidth)
    /// Plan limits per provider (Claude, Codex), shown at the bottom of the open list.
    var usage: [Source: ProviderUsage] = [:]
    /// The hovered row whose preview is open, and the agent's latest words per session.
    var previewKey: SessionKey?
    var previews: [SessionKey: String] = [:]

    @ObservationIgnored private var server: EventSocketServer?
    @ObservationIgnored private var maintenanceTimer: Timer?
    @ObservationIgnored private var rollouts = CodexRollouts()
    @ObservationIgnored private var scanningCodex = false
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private let watchers = TranscriptWatchers()
    @ObservationIgnored private let cloud = CloudPoller()
    @ObservationIgnored private let codexCloud = CloudPoller(
        client: CodexCloudClient(), busyInterval: CloudPollSchedule.codexBusyInterval,
        goneMessage: "Codex Cloud unavailable: the API may have changed.")
    @ObservationIgnored let usagePoller = UsagePoller()
    @ObservationIgnored private var titleLookups: [SessionKey: Date] = [:]
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var titleWatch: FileWatch?
    /// When each source's last hook event arrived; read by the menu when it opens.
    @ObservationIgnored private(set) var lastEventAt: [Source: Date] =
        Dictionary(uniqueKeysWithValues: Source.choices.compactMap { s in AppSettings.lastEvent(s).map { (s, $0) } })
    /// Set by `stop()`: nothing may write to disk after it (the uninstaller deletes the files).
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var serverError: String?
    private static let log = Logger(subsystem: "com.agentglance.app", category: "model")
    /// Per-transcript background-task scans, read incrementally off the main thread.
    @ObservationIgnored private let backgroundScans = BackgroundScans()
    /// Transcript size and date at the last turn check, so an unchanged file isn't re-read.
    @ObservationIgnored private var checkedTranscripts: [SessionKey: (Date, UInt64)] = [:]
    /// The sweep's period, and how quiet a working session must be before its transcript is
    /// read to see whether the turn ended without a `Stop` hook reaching the app.
    static let sweepInterval: TimeInterval = 2
    static let quietBeforeCheck: TimeInterval = 1.5

    func start() {
        if let saved = Persistence.load() { store.restore(saved) }
        store.didChange = { [weak self] in self?.scheduleSave() }
        startServer()
        for (source, poller) in [(Source.cloud, cloud), (.codexCloud, codexCloud)] {
            poller.busy = { [weak self] in
                self?.store.sessions.contains { $0.key.source == source && $0.state.isActive } ?? false
            }
            poller.onSessions = { [weak self] rows in self?.store.syncCloud(rows, source: source, now: Date()) }
            poller.onProblem = { [weak self] problem in
                if self?.cloudProblems[source] != problem { self?.cloudProblems[source] = problem }
            }
        }
        // Credentialed work waits for the user's answer to the first-run question.
        updateCloud()
        // Usage polling is independent of local session tracking.
        usagePoller.sources = { [weak self] in
            guard let self, self.showUsageLimits else { return [] }
            return self.enabledSources
        }
        usagePoller.liveFetchAllowed = { AppSettings.consentRecorded && AppSettings.showUsageLimits }
        // Last numbers from before a relaunch, dimmed as stale until a fresh fetch replaces them.
        for u in UsageLimits.loadCache(from: Paths.usageCache) { usage[u.source] = u }
        usagePoller.onUpdate = { [weak self] u in
            guard let self, !self.stopped else { return }
            // Codex's log fallback can be older than what is already shown: keep the newer.
            if let shown = usage[u.source], shown.fetchedAt > u.fetchedAt { return }
            usage[u.source] = u
            UsageLimits.saveCache(Array(usage.values), to: Paths.usageCache)
        }
        usagePoller.start()
        watchTitleSources()
        let timer = Timer(timeInterval: Self.sweepInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.maintain() }
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        maintenanceTimer = timer
        maintain()
        refreshTitlesNow()
    }

    /// Stops everything. `save: false` (uninstalling) writes nothing more: not the rows, not the
    /// usage cache, not the socket.
    func stop(save: Bool = true) {
        stopped = true
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
        titleWatch?.stop()
        watchers.stopAll()
        server?.stop()
        cloud.stop()
        codexCloud.stop()
        usagePoller.stop()
        saveTask?.cancel()
        store.didChange = nil
        if save { Persistence.save(store.snapshot) }
    }

    /// Titles change in the Claude app's session records and Codex's index: react to those
    /// files changing instead of polling. A path that doesn't exist yet can't be watched, so
    /// maintenance calls this again now and then to pick up one that has appeared since.
    private func watchTitleSources() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = [ClaudeSessionIndex.defaultRoot.path, home.appendingPathComponent(".codex/session_index.jsonl").path]
        if let titleWatch, titleWatch.watchedPaths == FileWatch.existing(paths) { return }
        titleWatch?.stop()
        titleWatch = FileWatch(paths: paths) { [weak self] changed in
            self?.titleSourcesChanged(changed)
        }
    }

    /// (Re)binds the hook socket. Also called by maintenance if the socket file disappears,
    /// so hooks can always reach the app.
    private func startServer() {
        guard !stopped else { return }
        server?.stop()
        do {
            server = try EventSocketServer(path: Paths.socket) { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
            server?.start()
            serverBound = true
            serverError = nil
        } catch {
            server = nil
            serverBound = false
            // Maintenance retries every 2 s: log each different failure once, not each retry.
            let message = error.localizedDescription
            if message != serverError {
                serverError = message
                Self.log.error("Couldn't bind the hook socket: \(message, privacy: .public)")
            }
        }
    }

    /// Cloud polling runs only with the user's consent and the cloud source on. Turning it on
    /// is also the user's retry: a keychain that refused earlier may be asked again.
    func setCloud(enabled: Bool) {
        if enabled && AppSettings.consentRecorded { Credentials.resetKeychainBackoff() }
        updateCloud()
    }

    /// Follows cloud sessions as chosen. Codex's also need Codex itself on, whose login they use.
    func updateCloud() {
        let on = !stopped && enabledSources.contains(.cloud) && AppSettings.consentRecorded
        if on { cloud.start() } else { cloud.stop() }
        if on && enabledSources.contains(.codex) { codexCloud.start() } else { codexCloud.stop() }
    }

    /// "Show usage limits". Turning it on asks again right away (and lets a keychain that
    /// refused before be asked again); turning it off makes the poller drop any login it held.
    func setUsageLimits(_ on: Bool) {
        AppSettings.showUsageLimits = on
        showUsageLimits = on
        if on { usagePoller.resetKeychainBackoff() }
        usagePoller.refreshNow()
    }

    func handle(_ event: HookEvent) {
        guard enabledSources.contains(event.source) else { return }
        noteEvent(from: event.source)
        var event = event
        if let pid = event.pid { event.processStartedAt = SessionProcesses.startTime(pid: pid) }
        let key = SessionKey(source: event.source, id: event.sessionId)
        store.apply(event, now: Date())
        checkedTranscripts[key] = nil
        let session = store.sessions.first { $0.key == key }
        // Titles: keep asking until the app's own title exists (the Claude app names a
        // session a few seconds after its first prompt), and re-read at turn edges for renames.
        let turnEdge = ["UserPromptSubmit", "Stop", "StopFailure"].contains(event.name)
        if let session, !session.titleIsFinal || turnEdge {
            refreshTitle(key, transcriptPath: session.transcriptPath, throttle: !turnEdge)
        }
        if event.name == "Stop", let session, session.state == .done, let path = session.transcriptPath {
            checkHalt(session, path: path)
        }
        syncWatchers()
    }

    /// A turn that `Stop`s on Claude Code's own error entry (out of usage, an API error) shows
    /// as halted rather than done.
    private func checkHalt(_ row: Session, path: String) {
        Task.detached(priority: .utility) {
            guard let tail = TranscriptSignals.readTail(URL(fileURLWithPath: path), bytes: TranscriptSignals.reconcileTailBytes)
            else { return }
            // Only why it stopped matters here: the Stop itself already ended the turn.
            let (verdict, date) = TranscriptSignals.lastTurnEntry(tail: tail)
            guard verdict.isHalt else { return }
            await MainActor.run { [weak self] in
                self?.store.applyTurnState(verdict, writtenAt: date, for: row.key, now: Date(), observed: row)
            }
        }
    }

    private func syncWatchers() {
        guard !stopped else { return }
        watchers.sync(store.sessions) { [weak self] key, writtenAt in
            self?.store.markInterrupted(key, writtenAt: writtenAt, now: Date())
            self?.syncWatchers()
        }
    }

    func dismiss(_ key: SessionKey) {
        store.dismiss(key)
        if previewKey == key { showPreview(nil) }
        previews[key] = nil
        titleLookups[key] = nil
        checkedTranscripts[key] = nil
        backgroundScans.remove(key)
        syncWatchers()
    }

    /// When the provider's used-up limits all reset (the latest of them), if any is used up.
    func limitResetsAt(for source: Source, now: Date = Date()) -> Date? {
        guard showUsageLimits else { return nil }
        let provider = usage[source.isCodex ? .codex : .claude]
        return provider?.windows.filter { $0.isExhausted(at: now) }.compactMap(\.resetsAt).max()
    }

    /// Opens (or, with nil, closes) the preview under a row.
    func showPreview(_ key: SessionKey?) {
        previewKey = key
        if let key { loadPreview(key) }
    }

    /// Reads the agent's latest words from the session's transcript off the main thread, so
    /// the preview is ready by the time the pointer reaches the status text.
    func loadPreview(_ key: SessionKey) {
        guard let path = store.sessions.first(where: { $0.key == key })?.transcriptPath else { return }
        Task.detached(priority: .userInitiated) {
            let text = TranscriptPreview.lastAssistantText(path: path)
            await MainActor.run { [weak self] in
                guard let self, self.store.sessions.contains(where: { $0.key == key && $0.transcriptPath == path }),
                      self.previews[key] != text else { return }
                self.previews[key] = text
            }
        }
    }

    /// What the preview under a row shows: what a red or yellow row needs (unless the agent's
    /// latest words already say it), then those words. Nil when there is nothing to show.
    func preview(for session: Session) -> RowPreview? {
        let said = previews[session.key].map(Self.dropBlankLines).flatMap { $0.isEmpty ? nil : $0 }
        var need = session.state.needsUser || session.halt != nil ? session.detail.map(Self.dropBlankLines) : nil
        if let n = need, n.isEmpty || said?.contains(n.split(separator: "\n").first.map(String.init) ?? n) == true {
            need = nil
        }
        guard need != nil || said != nil else { return nil }
        return RowPreview(need: need, said: said)
    }

    static func dropBlankLines(_ text: String) -> String {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// Records that a source's hooks work. Saved at most once a minute per source, so a busy
    /// session doesn't write preferences on every tool call.
    private func noteEvent(from source: Source) {
        let now = Date()
        let saved = AppSettings.lastEvent(source)
        lastEventAt[source] = now
        if source == .codex && !codexHasEvents { codexHasEvents = true }
        if saved.map({ now.timeIntervalSince($0) > 60 }) ?? true { AppSettings.setLastEvent(source, now) }
    }

    /// Shows a one-line notice. `reveal`: it doesn't follow a click in the panel, so the list
    /// opens (and the panel shows) while it is up.
    func showNotice(_ text: String, seconds: Double = 4, reveal: Bool = false) {
        notice = text
        noticeRevealed = reveal
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled {
                self?.notice = nil
                self?.noticeRevealed = false
            }
        }
    }

    private func scheduleSave() {
        guard !stopped else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            Persistence.save(self.store.snapshot)
        }
    }

    private func refreshTitle(_ key: SessionKey, transcriptPath: String?, throttle: Bool = true) {
        guard !key.source.isCloud else { return }  // cloud titles come with every poll
        let now = Date()
        if throttle, let last = titleLookups[key], now.timeIntervalSince(last) < 3 { return }
        titleLookups[key] = now
        Task.detached(priority: .utility) {
            let app = key.source == .claude ? ClaudeSessionIndex.appState(cliSessionId: key.id) : nil
            let found: (String, Bool)? = switch key.source {
            case .claude:
                app?.title.map { ($0, true) }
                    ?? transcriptPath.flatMap { Titles.claude(transcriptPath: URL(fileURLWithPath: $0)) }.map { ($0, false) }
            case .codex: Titles.codex(threadId: key.id).map { ($0, true) }
            case .cloud, .codexCloud: nil
            }
            await MainActor.run { [weak self] in
                guard let self, self.titleLookups[key] == now else { return }
                if let (title, final) = found { self.store.setTitle(title, for: key, final: final) }
                if let app { self.store.applyAppState(app, for: key, now: Date()) }
            }
        }
    }

    /// Files changed among the title sources: re-read only the rows they belong to. The
    /// Claude app rewrites a session's record (often 500 KB) many times a second while it
    /// works, so a row is re-read at most every 0.25 s.
    private func titleSourcesChanged(_ paths: [String]) {
        let names = Set(paths.map { (($0 as NSString).lastPathComponent as NSString).replacingOccurrences(of: ".tmp", with: "") })
        let codexChanged = names.contains("session_index.jsonl")
        // A record file not seen before may belong to a row whose record wasn't found yet.
        let unknownRecord = ClaudeSessionIndex.recordFilesChanged(Array(names))
        for s in store.sessions {
            switch s.key.source {
            case .codex where codexChanged:
                scheduleRefresh(s.key)
            case .claude:
                if let known = ClaudeSessionIndex.knownRecordPath(cliSessionId: s.key.id) {
                    if names.contains((known as NSString).lastPathComponent) { scheduleRefresh(s.key) }
                } else if unknownRecord {
                    scheduleRefresh(s.key)  // its record may be the new file
                }
            default: break
            }
        }
    }

    private var refreshQueued: Set<SessionKey> = []
    private func scheduleRefresh(_ key: SessionKey) {
        guard refreshQueued.insert(key).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.refreshQueued.remove(key) != nil,
                      let s = self.store.sessions.first(where: { $0.key == key }) else { return }
                self.refreshTitle(key, transcriptPath: s.transcriptPath, throttle: false)
            }
        }
    }

    /// Re-reads every hook session's title and app state (on launch).
    private func refreshTitlesNow() {
        for s in store.sessions where !s.key.source.isCloud { scheduleRefresh(s.key) }
    }

    /// Background commands and async subagents that outlive a turn keep the row working.
    private var backgroundSweepRunning = false
    private func sweepBackgroundTasks() {
        guard !backgroundSweepRunning else { return }
        let rows = store.sessions.filter { $0.key.source == .claude && $0.state != .ended && $0.transcriptPath != nil }
        guard !rows.isEmpty else { return }
        backgroundSweepRunning = true
        let scans = backgroundScans
        Task.detached(priority: .utility) {
            var counts: [(Session, (agents: Int, commands: Int))] = []
            var starts: [String: Date]?
            for row in rows {
                guard let path = row.transcriptPath else { continue }
                let scan = scans.update(key: row.key, path: path)
                if scan.running.isEmpty {
                    if row.inBackground == true || row.backgroundWork > 0 { counts.append((row, (0, 0))) }
                    continue
                }
                // Look up the process table only once, and only with unfinished tasks.
                if starts == nil {
                    starts = SessionProcesses.bySession(scans.processStarts()) {
                        ClaudeSessionIndex.cliSessionId(hostSessionId: $0)
                    }
                }
                let start = starts?[row.key.id] ?? row.pidStartedAt
                counts.append((row, BackgroundTasks.counts(scan, processStartedAt: start)))
            }
            await MainActor.run { [weak self] in
                guard let self, !self.stopped else { return }
                self.backgroundSweepRunning = false
                for (row, n) in counts {
                    self.store.applyBackground(agents: n.agents, commands: n.commands, for: row.key, now: Date(), observed: row)
                }
            }
        }
    }

    private func sweepCodex() {
        guard consentRecorded, enabledSources.contains(.codex), !scanningCodex else { return }
        scanningCodex = true
        let previous = rollouts
        Task.detached(priority: .utility) {
            var reader = previous
            let snapshot = reader.scan()
            let updated = reader
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.scanningCodex = false
                guard !self.stopped, self.enabledSources.contains(.codex) else { return }
                self.rollouts = updated
                self.store.syncCodex(snapshot, now: Date())
                // A resumed thread may already have a new host after a relaunch.
                // Attach it before expiring rows which refer to the old process.
                self.store.reconcileProcesses(now: Date(), source: .codex)
                if snapshot.hasActivity && !self.codexHasEvents { self.codexHasEvents = true }
                for s in self.store.sessions where s.codexWriter == true && !s.titleIsFinal {
                    self.refreshTitle(s.key, transcriptPath: s.transcriptPath)
                }
            }
        }
    }

    /// Every 2 s: keep the socket alive, and catch turns that ended or were stopped without a
    /// hook reaching the app (Esc, a denied permission, or the app wasn't running at the time).
    /// Every minute it also re-reads unfinished titles, in case a file event was missed.
    private func maintain() {
        ticks += 1
        if !FileManager.default.fileExists(atPath: Paths.socket.path) { startServer() }
        if ticks % 15 == 0 { watchTitleSources() }  // every 30 s: a title file that appeared since
        if ticks % 30 == 1 {
            for s in store.sessions where !s.key.source.isCloud && !s.titleIsFinal {
                refreshTitle(s.key, transcriptPath: s.transcriptPath, throttle: false)
            }
        }
        if consentRecorded && enabledSources.contains(.codex) {
            store.reconcileProcesses(now: Date(), source: .claude)
            sweepCodex()
        } else {
            store.reconcileProcesses(now: Date())
        }
        sweepBackgroundTasks()
        let now = Date()
        let candidates = store.sessions.filter {
            $0.key.source.usesHooks && $0.codexWriter != true && $0.state != .ended && !$0.isHalted && $0.transcriptPath != nil && $0.inBackground != true
                && now.timeIntervalSince($0.updatedAt) > Self.quietBeforeCheck
        }
        let live = Set(candidates.map(\.key))
        checkedTranscripts = checkedTranscripts.filter { live.contains($0.key) }
        guard !candidates.isEmpty else { syncWatchers(); return }
        let checked = checkedTranscripts
        let quiet = Self.quietBeforeCheck
        Task.detached(priority: .utility) {
            var verdicts: [(Session, (state: TranscriptSignals.TurnState, date: Date?))] = []
            var seen: [SessionKey: (Date, UInt64)] = [:]
            for s in candidates {
                guard let path = s.transcriptPath,
                      let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let modified = attrs[.modificationDate] as? Date,
                      let size = (attrs[.size] as? NSNumber)?.uint64Value,
                      Date().timeIntervalSince(modified) > quiet,
                      // Written after the last hook event: an older end-of-turn belongs to the
                      // previous turn, not this one.
                      modified > s.updatedAt else { continue }
                if let prev = checked[s.key], prev.0 == modified, prev.1 == size { continue }  // unchanged
                guard let tail = TranscriptSignals.readTail(URL(fileURLWithPath: path), bytes: TranscriptSignals.reconcileTailBytes)
                else { continue }
                seen[s.key] = (modified, size)
                verdicts.append((s, TranscriptSignals.lastTurnEntry(tail: tail)))
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.checkedTranscripts.merge(seen) { _, new in new }
                for (row, v) in verdicts {
                    self.store.applyTurnState(v.state, writtenAt: v.date, for: row.key, now: Date(), observed: row)
                }
                self.syncWatchers()
            }
        }
    }
}

/// Small persisted preferences. Every write goes through `set`, which does nothing once
/// `writesSuppressed` is on: the uninstaller removes the whole defaults domain, and a write
/// after that would quietly bring it back.
@MainActor
enum AppSettings {
    private static var defaults: UserDefaults { .standard }
    static var writesSuppressed = false

    private static func set(_ value: Any?, _ key: String) {
        guard !writesSuppressed else { return }
        defaults.set(value, forKey: key)
    }

    /// Brings an older install's preferences up to date (see `SettingsMigration`). Run before
    /// anything reads them.
    static func migrate() {
        SettingsMigration.run(defaults)
    }

    /// Sources are off until the user turns them on (in the first-run question or the menu);
    /// an install from before that question had them on, and is migrated to say so. A
    /// `swift run` build asks nothing and installs nothing, so it follows the hooks the
    /// installed app set up (but not cloud, which needs consent).
    static func isEnabled(_ source: Source) -> Bool {
        defaults.object(forKey: SettingsKeys.source(source)) as? Bool ?? (source.usesHooks && !isAppBundle)
    }

    static let isAppBundle = Bundle.main.bundlePath.hasSuffix(".app")

    static func setEnabled(_ source: Source, _ on: Bool) {
        set(on, SettingsKeys.source(source))
    }

    static var compactView: Bool {
        get { defaults.object(forKey: "compactView") as? Bool ?? true }
        set { set(newValue, "compactView") }
    }

    static var listWidth: Double {
        get {
            PanelMetrics.restoredWidth(saved: defaults.double(forKey: "panelWidth"),
                                       legacy: defaults.double(forKey: "listWidth"))
        }
        set { set(PanelMetrics.clampedWidth(newValue), "panelWidth") }
    }

    static var hooksConsentAsked: Bool {
        get { defaults.bool(forKey: SettingsKeys.hooksConsentAsked) }
        set { set(newValue, SettingsKeys.hooksConsentAsked) }
    }

    /// The first-run question was answered, so the settings below are the user's own.
    static var consentRecorded: Bool { SettingsMigration.consentRecorded(defaults) }

    /// Records the answer to the first-run question (either button).
    static func recordConsent() {
        hooksConsentAsked = true
        set(SettingsMigration.currentConsentVersion, SettingsKeys.consentVersion)
    }

    /// Off for a fresh install until the user agrees; on for an install that had the meters.
    static var showUsageLimits: Bool {
        get { defaults.bool(forKey: SettingsKeys.showUsageLimits) }
        set { set(newValue, SettingsKeys.showUsageLimits) }
    }

    static var checkForUpdates: Bool {
        get { defaults.bool(forKey: SettingsKeys.checkForUpdates) }
        set { set(newValue, SettingsKeys.checkForUpdates) }
    }

    static var keyboardShortcuts: Bool {
        get { defaults.object(forKey: SettingsKeys.keyboardShortcuts) as? Bool ?? true }
        set { set(newValue, SettingsKeys.keyboardShortcuts) }
    }

    static var lastUpdateCheck: Date? {
        get { defaults.object(forKey: SettingsKeys.lastUpdateCheck) as? Date }
        set { set(newValue, SettingsKeys.lastUpdateCheck) }
    }

    static var skipMoveAlert: Bool {
        get { defaults.bool(forKey: SettingsKeys.skipMoveAlert) }
        set { set(newValue, SettingsKeys.skipMoveAlert) }
    }

    /// Set once the notice about Codex re-trusting the moved hooks has been shown.
    static var codexRetrustNoticeShown: Bool {
        get { defaults.bool(forKey: "codexRetrustNoticeShown") }
        set { set(newValue, "codexRetrustNoticeShown") }
    }

    static func lastEvent(_ source: Source) -> Date? {
        defaults.object(forKey: SettingsKeys.lastEvent(source)) as? Date
    }

    static func setLastEvent(_ source: Source, _ date: Date) {
        set(date, SettingsKeys.lastEvent(source))
    }

    /// Every preference with its value, for Copy Debug Info (none of them is private).
    static var summary: [(String, String)] {
        [
            (SettingsKeys.hooksConsentAsked, "\(hooksConsentAsked)"),
            (SettingsKeys.consentVersion, "\(defaults.integer(forKey: SettingsKeys.consentVersion))"),
            (SettingsKeys.showUsageLimits, "\(showUsageLimits)"),
            (SettingsKeys.checkForUpdates, "\(checkForUpdates)"),
            (SettingsKeys.keyboardShortcuts, "\(keyboardShortcuts)"),
            ("compactView", "\(compactView)"),
            (PrivateAPIPolicy.plainGlassKey, "\(defaults.bool(forKey: PrivateAPIPolicy.plainGlassKey))"),
        ]
    }
}
