import AgentGlanceCore
import Foundation
import Observation

/// Owns the session table, the socket server and the cloud poller, keeps titles fresh, and
/// saves the table so rows survive relaunches until the Mac restarts.
@Observable @MainActor
final class AppModel {
    let store = SessionStore()
    /// One-line notice shown in the panel (for example after a failed delivery).
    var notice: String?
    /// Why cloud sessions can't be listed right now, if they can't.
    var cloudProblem: String?
    var enabledSources: Set<Source> = Set(Source.allCases.filter { AppSettings.isEnabled($0) })
    /// When true the panel rests as the pill and expands on hover; when false the list stays open.
    var compactView = AppSettings.compactView
    /// The open list's width, dragged by its right edge (height always fits every session).
    var listWidth = CGFloat(AppSettings.listWidth)
    /// The session being dictated into, and the live transcript (Task 9).
    var dictatingKey: SessionKey?
    var transcript = ""

    @ObservationIgnored private var server: EventSocketServer?
    @ObservationIgnored private var maintenanceTimer: Timer?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private let watchers = TranscriptWatchers()
    @ObservationIgnored private let cloud = CloudPoller()
    @ObservationIgnored private var titleLookups: [SessionKey: Date] = [:]
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var titleWatch: FileWatch?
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
        cloud.busy = { [weak self] in
            self?.store.sessions.contains { $0.key.source == .cloud && $0.state != .done } ?? false
        }
        cloud.onSessions = { [weak self] rows in
            self?.store.syncCloud(rows, now: Date())
        }
        cloud.onProblem = { [weak self] problem in self?.cloudProblem = problem }
        if enabledSources.contains(.cloud) { cloud.start() }
        // Titles change in the Claude app's session records and Codex's index: react to those
        // files changing instead of polling.
        let home = FileManager.default.homeDirectoryForCurrentUser
        titleWatch = FileWatch(paths: [ClaudeSessionIndex.defaultRoot.path, home.appendingPathComponent(".codex/session_index.jsonl").path]) { [weak self] in
            self?.refreshTitlesNow()
        }
        let timer = Timer(timeInterval: Self.sweepInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.maintain() }
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        maintenanceTimer = timer
        maintain()
        refreshTitlesNow()
    }

    func stop() {
        titleWatch?.stop()
        server?.stop()
        cloud.stop()
        saveTask?.cancel()
        Persistence.save(store.snapshot)
    }

    /// (Re)binds the hook socket. Also called by maintenance if the socket file disappears,
    /// so hooks can always reach the app.
    private func startServer() {
        server?.stop()
        server = try? EventSocketServer(path: Paths.socket) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        server?.start()
    }

    func setCloud(enabled: Bool) {
        if enabled { cloud.start() } else { cloud.stop() }
    }

    func handle(_ event: HookEvent) {
        guard enabledSources.contains(event.source) else { return }
        let key = SessionKey(source: event.source, id: event.sessionId)
        store.apply(event, now: Date())
        let session = store.sessions.first { $0.key == key }
        // Titles: keep asking until the app's own title exists (the Claude app names a
        // session a few seconds after its first prompt), and re-read at turn edges for renames.
        if session?.titleIsFinal == false || event.name == "UserPromptSubmit" || event.name == "Stop" {
            refreshTitle(key, transcriptPath: session?.transcriptPath, throttle: event.name != "Stop")
        }
        syncWatchers()
    }

    private func syncWatchers() {
        watchers.sync(store.sessions) { [weak self] key in
            self?.store.markInterrupted(key, now: Date())
            self?.syncWatchers()
        }
    }

    func dismiss(_ key: SessionKey) {
        store.dismiss(key)
        syncWatchers()
    }

    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            Persistence.save(self.store.snapshot)
        }
    }

    private func refreshTitle(_ key: SessionKey, transcriptPath: String?, throttle: Bool = true) {
        guard key.source != .cloud else { return }  // cloud titles come with every poll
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
            case .cloud: nil
            }
            await MainActor.run { [weak self] in
                if let (title, final) = found { self?.store.setTitle(title, for: key, final: final) }
                if let app { self?.store.applyAppState(app, for: key, now: Date()) }
            }
        }
    }

    /// A title source changed on disk: re-read titles of every hook session (each lookup reads
    /// one cached record file).
    private var titleRefreshPending = false
    private func refreshTitlesNow() {
        guard !titleRefreshPending else { return }
        titleRefreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.titleRefreshPending = false
                for s in self.store.sessions where s.key.source != .cloud {
                    self.refreshTitle(s.key, transcriptPath: s.transcriptPath, throttle: false)
                }
            }
        }
    }

    /// Background commands and async subagents that outlive a turn keep the row working.
    private var backgroundSweepRunning = false
    private func sweepBackgroundTasks() {
        guard !backgroundSweepRunning else { return }
        let rows = store.sessions.compactMap { s -> (SessionKey, String, Bool)? in
            guard s.key.source == .claude, let path = s.transcriptPath else { return nil }
            return (s.key, path, s.inBackground == true)
        }
        guard !rows.isEmpty else { return }
        backgroundSweepRunning = true
        let scans = backgroundScans
        Task.detached(priority: .utility) {
            var launched: [(SessionKey, BackgroundTasks.Scan)] = []
            var flagged: [SessionKey] = []
            for (key, path, inBackground) in rows {
                let scan = scans.update(key: key, path: path)
                if !scan.running.isEmpty { launched.append((key, scan)) } else if inBackground { flagged.append(key) }
            }
            // Only ask `ps` which session processes are alive when some task looks unfinished.
            let starts = launched.isEmpty ? [:] : SessionProcesses.startTimes()
            let counts = launched.map { ($0.0, BackgroundTasks.running($0.1, processStartedAt: starts[$0.0.id])) }
                + flagged.map { ($0, 0) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.backgroundSweepRunning = false
                for (key, n) in counts { self.store.applyBackground(running: n, for: key, now: Date()) }
            }
        }
    }

    /// Every 2 s: keep the socket alive, and catch turns that ended or were stopped without a
    /// hook reaching the app (Esc, a denied permission, or the app wasn't running at the time).
    /// Every minute it also re-reads unfinished titles, in case a file event was missed.
    private func maintain() {
        ticks += 1
        if !FileManager.default.fileExists(atPath: Paths.socket.path) { startServer() }
        if ticks % 30 == 1 {
            for s in store.sessions where s.key.source != .cloud && !s.titleIsFinal {
                refreshTitle(s.key, transcriptPath: s.transcriptPath, throttle: false)
            }
        }
        sweepBackgroundTasks()
        let now = Date()
        let candidates = store.sessions.filter {
            $0.key.source == .claude && $0.state != .done && $0.transcriptPath != nil && $0.inBackground != true
                && now.timeIntervalSince($0.updatedAt) > Self.quietBeforeCheck
        }
        let live = Set(candidates.map(\.key))
        checkedTranscripts = checkedTranscripts.filter { live.contains($0.key) }
        guard !candidates.isEmpty else { syncWatchers(); return }
        let checked = checkedTranscripts
        let quiet = Self.quietBeforeCheck
        Task.detached(priority: .utility) {
            var verdicts: [(SessionKey, TranscriptSignals.TurnState)] = []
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
                seen[s.key] = (modified, size)
                if let prev = checked[s.key], prev.0 == modified, prev.1 == size { continue }  // unchanged
                guard let tail = TranscriptSignals.readTail(URL(fileURLWithPath: path), bytes: TranscriptSignals.reconcileTailBytes)
                else { continue }
                verdicts.append((s.key, TranscriptSignals.turnState(tail: tail)))
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.checkedTranscripts.merge(seen) { _, new in new }
                for (key, verdict) in verdicts {
                    switch verdict {
                    case .ended: self.store.markTurnEnded(key, now: Date())
                    case .interrupted: self.store.markInterrupted(key, now: Date())
                    case .unknown: break
                    }
                }
                self.syncWatchers()
            }
        }
    }
}

/// Small persisted preferences.
enum AppSettings {
    static func isEnabled(_ source: Source) -> Bool {
        UserDefaults.standard.object(forKey: "source.\(source.rawValue)") as? Bool ?? true
    }

    static func setEnabled(_ source: Source, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "source.\(source.rawValue)")
    }

    static var compactView: Bool {
        get { UserDefaults.standard.object(forKey: "compactView") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "compactView") }
    }

    static var listWidth: Double {
        get {
            let saved = UserDefaults.standard.double(forKey: "listWidth")
            return PanelMetrics.clampedWidth(saved == 0 ? PanelMetrics.defaultWidth : saved)
        }
        set { UserDefaults.standard.set(PanelMetrics.clampedWidth(newValue), forKey: "listWidth") }
    }

    static var hooksConsentAsked: Bool {
        get { UserDefaults.standard.bool(forKey: "hooksConsentAsked") }
        set { UserDefaults.standard.set(newValue, forKey: "hooksConsentAsked") }
    }
}
