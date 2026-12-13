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
    /// Plan limits per provider (Claude, Codex), shown at the bottom of the open list.
    var usage: [Source: ProviderUsage] = [:]
    /// The hovered row whose preview is open, and the agent's latest words per session.
    var previewKey: SessionKey?
    var previews: [SessionKey: String] = [:]

    @ObservationIgnored private var server: EventSocketServer?
    @ObservationIgnored private var maintenanceTimer: Timer?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private let watchers = TranscriptWatchers()
    @ObservationIgnored private let cloud = CloudPoller()
    @ObservationIgnored let usagePoller = UsagePoller()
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
        usagePoller.sources = { [weak self] in self?.enabledSources ?? [] }
        // Last numbers from before a relaunch, dimmed as stale until a fresh fetch replaces them.
        for u in UsageLimits.loadCache(from: Paths.usageCache) { usage[u.source] = u }
        usagePoller.onUpdate = { [weak self] u in
            guard let self else { return }
            // Codex's log fallback can be older than what is already shown: keep the newer.
            if let shown = usage[u.source], shown.fetchedAt > u.fetchedAt { return }
            usage[u.source] = u
            UsageLimits.saveCache(Array(usage.values), to: Paths.usageCache)
        }
        usagePoller.start()
        // Titles change in the Claude app's session records and Codex's index: react to those
        // files changing instead of polling.
        let home = FileManager.default.homeDirectoryForCurrentUser
        titleWatch = FileWatch(paths: [ClaudeSessionIndex.defaultRoot.path, home.appendingPathComponent(".codex/session_index.jsonl").path]) { [weak self] changed in
            self?.titleSourcesChanged(changed)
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
        watchers.stopAll()
        server?.stop()
        cloud.stop()
        usagePoller.stop()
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
        var event = event
        if let pid = event.pid { event.processStartedAt = SessionProcesses.startTime(pid: pid) }
        let key = SessionKey(source: event.source, id: event.sessionId)
        store.apply(event, now: Date())
        let session = store.sessions.first { $0.key == key }
        // Titles: keep asking until the app's own title exists (the Claude app names a
        // session a few seconds after its first prompt), and re-read at turn edges for renames.
        if session?.titleIsFinal == false || event.name == "UserPromptSubmit" || event.name == "Stop" {
            refreshTitle(key, transcriptPath: session?.transcriptPath, throttle: event.name != "Stop")
        }
        if event.name == "Stop", let path = session?.transcriptPath { checkHalt(key, path: path) }
        syncWatchers()
    }

    /// A turn that `Stop`s on Claude Code's own error entry (out of usage, an API error) shows
    /// as halted rather than done.
    private func checkHalt(_ key: SessionKey, path: String) {
        Task.detached(priority: .utility) {
            guard let tail = TranscriptSignals.readTail(URL(fileURLWithPath: path), bytes: TranscriptSignals.reconcileTailBytes)
            else { return }
            // Only why it stopped matters here: the Stop itself already ended the turn.
            let verdict = TranscriptSignals.turnState(tail: tail)
            guard verdict.isHalt else { return }
            await MainActor.run { [weak self] in self?.store.applyTurnState(verdict, for: key, now: Date()) }
        }
    }

    private func syncWatchers() {
        watchers.sync(store.sessions) { [weak self] key, writtenAt in
            self?.store.markInterrupted(key, writtenAt: writtenAt, now: Date())
            self?.syncWatchers()
        }
    }

    func dismiss(_ key: SessionKey) {
        store.dismiss(key)
        syncWatchers()
    }

    /// When the provider's used-up limits all reset (the latest of them), if any is used up.
    func limitResetsAt(for source: Source, now: Date = Date()) -> Date? {
        let provider = usage[source == .codex ? .codex : .claude]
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
                guard let self, self.previews[key] != text else { return }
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
        for s in store.sessions where s.key.source != .cloud { scheduleRefresh(s.key) }
    }

    /// Background commands and async subagents that outlive a turn keep the row working.
    private var backgroundSweepRunning = false
    private func sweepBackgroundTasks() {
        guard !backgroundSweepRunning else { return }
        let rows = store.sessions.compactMap { s -> (SessionKey, String, Bool, Date?)? in
            guard s.key.source == .claude, let path = s.transcriptPath else { return nil }
            return (s.key, path, s.inBackground == true || s.backgroundWork > 0, s.pidStartedAt)
        }
        guard !rows.isEmpty else { return }
        backgroundSweepRunning = true
        let scans = backgroundScans
        Task.detached(priority: .utility) {
            var launched: [(SessionKey, BackgroundTasks.Scan)] = []
            var flagged: [SessionKey] = []
            var hookProcess: [String: Date] = [:]
            for (key, path, inBackground, pidStartedAt) in rows {
                hookProcess[key.id] = pidStartedAt
                let scan = scans.update(key: key, path: path)
                if !scan.running.isEmpty { launched.append((key, scan)) } else if inBackground { flagged.append(key) }
            }
            // Only read the process table when some task looks unfinished.
            let started = launched.isEmpty ? [:] : SessionProcesses.bySession(scans.processStarts()) {
                ClaudeSessionIndex.cliSessionId(hostSessionId: $0)
            }
            // Terminal sessions carry no id in their arguments: the hook's process stands in.
            let counts = launched.map {
                ($0.0, BackgroundTasks.counts($0.1, processStartedAt: started[$0.0.id] ?? hookProcess[$0.0.id]))
            }
                + flagged.map { ($0, (agents: 0, commands: 0)) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.backgroundSweepRunning = false
                for (key, n) in counts {
                    self.store.applyBackground(agents: n.agents, commands: n.commands, for: key, now: Date())
                }
            }
        }
    }

    /// A row still working or waiting whose agent process has exited (window closed, crash,
    /// killed, or Agent Glance wasn't running when it ended): one syscall per such row.
    private func endRowsOfExitedProcesses() {
        for s in store.sessions where s.state != .done || s.inBackground == true {
            guard let pid = s.pid, let started = s.pidStartedAt else { continue }
            // Gone, or the number now belongs to a newer process.
            guard let current = SessionProcesses.startTime(pid: pid), abs(current.timeIntervalSince(started)) < 1 else {
                store.processEnded(s.key, now: Date())
                continue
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
        endRowsOfExitedProcesses()
        sweepBackgroundTasks()
        let now = Date()
        let candidates = store.sessions.filter {
            $0.key.source != .cloud && $0.state != .done && $0.transcriptPath != nil && $0.inBackground != true
                && now.timeIntervalSince($0.updatedAt) > Self.quietBeforeCheck
        }
        let live = Set(candidates.map(\.key))
        checkedTranscripts = checkedTranscripts.filter { live.contains($0.key) }
        guard !candidates.isEmpty else { syncWatchers(); return }
        let checked = checkedTranscripts
        let quiet = Self.quietBeforeCheck
        Task.detached(priority: .utility) {
            var verdicts: [(SessionKey, (state: TranscriptSignals.TurnState, date: Date?))] = []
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
                verdicts.append((s.key, TranscriptSignals.lastTurnEntry(tail: tail)))
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.checkedTranscripts.merge(seen) { _, new in new }
                for (key, v) in verdicts { self.store.applyTurnState(v.state, writtenAt: v.date, for: key, now: Date()) }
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
