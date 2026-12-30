# How Agent Glance works

This is the maintainer's map of the app: where events come from, how a row's state is decided, and what each part reads, writes and asks the network for. For what the interfaces of Claude Code, the Claude app and Codex actually look like, see [reverse-engineering-notes.md](reverse-engineering-notes.md).

## Targets

| Target | What it is |
| --- | --- |
| `AgentGlanceCore` | Pure logic with unit tests: the session state machine, hook installer, transcript parsing, usage and cloud parsing, persistence, deep links, policies. No AppKit. |
| `AgentGlance` | The menu bar app: AppKit and SwiftUI, Accessibility, network clients, the menu. Kept thin; decisions that can be tested live in Core. |
| `agent-glance-hook` | A tiny Darwin-only binary the agents run on every hook event. No Foundation, so it starts fast. |

Tests are in `Tests/AgentGlanceCoreTests` and cover Core only. Run them with `scripts/test.sh`.

## From a hook to a row

1. **Hooks.** Claude Code (`~/.claude/settings.json`) and Codex (`~/.codex/hooks.json`) each get one entry per event Agent Glance uses (both use `UserPromptSubmit`, `PreToolUse`, `PermissionRequest`, `PostToolUse`, `Stop` and `SessionEnd`). Claude also uses `PostToolUseFailure`, `Notification` and `StopFailure`. Tool events use matcher `*`, timeout 2 s.
2. **The command** is built in one place, `HookInstaller.command(helperPath:source:)`:

   ```
   '<helper path, each ' written as '\''>' --source claude 2>/dev/null || true
   ```

   It points at a stable copy of the helper, `~/Library/Application Support/AgentGlance/bin/agent-glance-hook`, never into the app bundle. On every launch `HookHelper.install` copies the bundled helper there when the bytes differ: fresh `Data` to a temp file in the same folder, mode 0755, no `com.apple.quarantine`, then an atomic rename. Because the path never changes, moving, updating, translocating or trashing the app never changes the hook command, and Codex (which keys trust by position and hash) doesn't ask to trust the hooks again. With the app gone, `|| true` keeps the hook from showing as a failure in the agent.
3. **The helper** reads all of stdin (so the agent never sees a broken pipe), keeps payloads up to 8 MB (a larger one is dropped, not cut), prints nothing and always exits 0. It finds the agent process that ran it (the nearest ancestor that isn't a shell, since hooks run through `sh -c`) and writes `{"source", "pid", "payload"}` to `events.sock`. If the app isn't listening it gives up at once; a stalled write times out after 0.5 s.
4. **`EventSocketServer`** accepts one message per connection, with a 1 s deadline per client, and decodes a `HookEvent`. It only wakes when a hook connects. The maintenance timer re-binds the socket if its file disappears.
5. **`SessionStore.apply`** updates the row (see below). The store's change callback saves `sessions.json` 0.4 s later.

All files live in `~/Library/Application Support/AgentGlance` (`Paths.supportDir`), created 0700 and tightened to 0700 if an older version left it looser: the socket would otherwise accept fake events from any local user.

### Installing and removing hooks (`HookInstaller`)

- Our entries are recognized by their command containing `agent-glance-hook`. Nothing else changes in content, including the order of the user's own hooks within an event. The file is written back with `JSONSerialization` (`.prettyPrinted`, `.sortedKeys`, `.withoutEscapingSlashes`), though, so its formatting and the order of object keys may change.
- `install()` removes our hook from every event key (so an event we stopped using doesn't linger), then puts the current entry under each wanted event. An entry that is only ours is replaced where it sits; an entry that mixes the user's hook with ours keeps the user's part. Nothing is written when the result equals the file.
- `isCurrent()` is true when each wanted event has exactly one entry of ours, equal to what `install()` would write, and no other event has one. The app reinstalls when it isn't.
- `uninstall()` writes nothing (not even the modification time changes) when nothing of ours was found.
- A `hooks` value that isn't an object, or a wanted event whose value isn't a list, is refused with `malformedSettings` instead of being overwritten. Invalid JSON is refused too.
- Symlinks are resolved, so a settings file linked from a dotfiles repo stays a link and the target is edited. Before the first real write, a byte copy is saved as `<file>.agentglance-bak` (0600), next to the resolved file: for a symlinked settings file that is the link's target folder (a dotfiles repo, say), not `~/.claude` or `~/.codex`. A new settings file is created 0600; an existing one keeps its mode.

## One copy at a time

`main.swift` takes an `flock` on `instance.lock` before the app starts, so a second copy (say, a dev build next to the installed one) can't take over the socket and freeze the first one's rows. A copy that finds the lock held waits up to 3 s (a relaunch after an update), then posts the distributed notification `com.agentglance.app.secondLaunch` with its bundle path and version, and exits. The running copy shows its panel and, when the other copy is a different version or path, says "Another copy (vX) was opened. Quit this one to switch."

## Session state

Each row is a `Session` keyed by source and id, with one of five states (`working`, `permission`, `question`, `done`, `ended`) plus flags. `SessionStore` is the state machine; `Session.finish` is the single way a row stops working, so no path can leave a stale flag behind.

- **Hooks drive the state.** `UserPromptSubmit` and tool events mean working; `PermissionRequest` means red; questions (`AskUserQuestion`, Codex's `request_user_input_async`) mean yellow; `Stop` means done.
- **Codex discovery.** With Codex enabled, every 2 s `CodexRollouts` checks which user rollouts under `~/.codex/sessions` a local `codex` process has open for writing. It reads metadata and an initial 2 MiB tail, then only appended lines. This finds running threads even when no hook arrives. On discovery, finished turns older than 30 minutes are skipped. Thread IDs merge with hook rows, and older events leave newer hook details intact. Two successful scans missing a previously open file end that thread independently of others sharing its process. Dismissals persist until new activity.
- **Turns that end without a hook.** Every 2 s the app re-reads changed transcripts of other open local sessions that have been quiet for 1.5 s, to catch turns that ended or were stopped (Esc, a denied permission) without a hook reaching it. The transcripts of Claude rows that aren't done are also watched with kqueue (`TranscriptWatchers`) for the `[Request interrupted by user` entry that Esc or a denial writes.
- **Waiting on you after a turn.** A finished Claude turn that ends on the Claude app's closing question (with buttons), or whose summary says it is blocked on you, turns the row yellow with what it needs. No hook reports this; it is read from the Claude app's session record (`ClaudeSessionIndex.appState`).
- **Subagents.** While subagents run, the row says how many ("5 subagents") instead of whichever tool one of them just used. A permission one of them asks for keeps the row red while the others carry on, until that tool call itself runs (`permissionFor`).
- **Background work.** When a turn ends with async subagents or background commands still running, the row stays working ("3 subagents", "2 tasks in background") until Claude Code writes each task's completion notice, or the session's process exits (`BackgroundTasks`).
- **Halted turns.** A turn that stops because the plan's usage limit ran out shows a hollow gray ring, a dimmed title and `Limit · 2h 13m` counting down to the reset. Codex writes the failure to its session log. Claude Code reports `StopFailure` with an error code, with the transcript as a fallback. Cloud sessions use the provider’s limit notice in `status_line`. The full notice is available on hover. A turn that stops on another error shows `Stopped by an error`.
- **Ended processes.** Both `SessionEnd` and the process check mark local rows `Ended`, including idle rows that had finished their last turn. Archiving in the Claude app also ends the local row. The process check compares the pid and recorded start time to handle pid reuse. Ended rows ignore late transcript reads and background counts and are excluded from jump targets. A new prompt resumes the row.
- **Titles and renames** come from the Claude app's session records and Codex's `session_index.jsonl`, watched with FSEvents. Until the app's own title exists, a stand-in from the transcript, first prompt or folder is shown. The Claude app rewrites a busy session's record many times a second, so a row is re-read at most every 0.25 s.
- **Previews.** Pointing at a row's status text reads the agent's latest words from the transcript tail off the main thread (`TranscriptPreview`), plus the full command or question for a red or yellow row.

### Persistence

Rows are saved to `sessions.json` and reloaded on launch. The file stores the boot time and is ignored once the Mac has restarted, so rows last until you close them or restart. Rows are decoded one by one, so one that can't be read (say, written by a newer build) is dropped alone; a file that can't be read at all is moved aside as `sessions.unreadable.json`. `usage.json` keeps the last usage numbers the same way, one provider at a time.

## Opening a session

`SessionFocuser.open` decides where to go with the pure function `FocusRoute.choose` and returns a `FocusOutcome` whose `notice` is the one honest sentence to show:

1. It checks that the session's pid still belongs to the process the hook reported (start time within 1 ms), then walks up the parent processes with `sysctl` to the first regular app.
2. If that app is a terminal or editor, it is brought forward, even when a deep link exists. This covers `claude` and Codex CLI sessions, including Claude sessions resumed in a terminal. The tab or pane can't be chosen ("Opened Terminal; Agent Glance can't pick the tab.").
3. Otherwise, with a deep link and the app installed, the link is opened: `claude://claude.ai/epitaxy/local_<uuid>` (the Claude app's id, looked up from its session records by `cliSessionId`) or `codex://threads/<id>`. For Claude it then checks the session is showing.
4. Otherwise, if the process runs under Claude or Codex itself, that app is activated ("couldn't confirm the session").
5. With no usable desktop link or host, a click on an ended session offers to copy `claude --resume <uuid>` or `codex resume <uuid>` if its id is a canonical UUID. The command is never executed automatically. A live session with no reachable host returns `hostNotFound`.

Cloud rows open `claude://claude.ai/epitaxy/<cse_id>` in the Claude app, or `https://claude.ai/code/<id>` in the browser when the app isn't installed.

### ⌘-click: the pinned pop-out (`ClaudePopout`)

macOS only lets the app that owns a window keep it on top, and the Claude app has no link that opens a session popped out. So Agent Glance drives the Claude app through Accessibility: the session's sidebar menu → Open in → New window, then the new window's "Keep window on top" pin. Keys are sent to the Claude app only (`CGEvent.postToPid`), and only while the menu item or pin they are meant for has the keyboard focus there. The session is found by its title, and the controls by their English labels. A session missing from the sidebar is first opened in the main window and popped out from there; if Claude isn't running it is started through the deep link and tried once more after 3 s. When something is missing, the session opens the normal way and a notice says why (`appNotRunning`, `needsAccessibility`, `controlsNotFound`, `notListed`). Codex rows open in Codex with a notice: its controls did not respond to Accessibility when tested.

## Dictation and delivery (disabled in the current build)

- `Dictation` uses Apple's on-device `SpeechAnalyzer` with `DictationTranscriber`. The microphone runs only between start and finish or cancel. The speech model is downloaded by macOS on first use.
- The panel has no dictation controls or recording shortcuts. The speech and delivery helpers remain in the source tree.
- `MessageSender` opens the session and only types when the outcome is `.verified`, Accessibility is granted (requested at most once per launch, at the moment it is first needed) and the frontmost app's focused element is a text input (`DeliveryPlan`). For Codex, verification requires a matching window title and a final thread name. Paste and Return target the verified process. The same input must still be focused and the clipboard unchanged before Return. Anything else is copied, with a notice from `FocusOutcome.copiedNotice` saying where to paste.
- The clipboard (`ClipboardPolicy`): the temporary item is marked `org.nspasteboard.TransientType` and `AutoGenerated` so clipboard managers skip it. A clipboard holding `org.nspasteboard.ConcealedType` (a password manager's) is never read or restored. The saved clipboard is put back only if nobody changed it since our write.

## Network

Nothing credentialed runs until the user has agreed in the first-run dialog and the matching setting is on (see Consent below).

### Logins (`Credentials`, in `CloudPoller.swift`)

- Read-only, never refreshed, written or logged, held in memory only while in use. Candidates, best first: the `claude` CLI's keychain item `Claude Code-credentials` (read with `/usr/bin/security find-generic-password`, the same way the CLI does, so the item's access list already allows it) while it hasn't expired, then `CLAUDE_CODE_OAUTH_TOKEN` from the environment of Claude Code processes the Claude app started (the app keeps that one fresh). The environment is parsed properly from `KERN_PROCARGS2` (`ProcessArguments`), never from argv. The login that worked last is reused, and the others are read only when it is refused (401/403).
- The keychain runs on a GCD thread with a 10 s timeout. Exit 44 means "not found" and is tried again next time. A cancelled or denied prompt (exit 128 or 51) pauses keychain reads until `Credentials.resetKeychainBackoff()`, which runs when the user turns usage limits or cloud sessions back on, so a denied prompt isn't repeated every minute. Any other failure (another exit status, `security` not running, the timeout) pauses reads for 20 minutes only (`KeychainBackoff.temporaryPause`), so the login is tried again on its own.
- Codex's login is `tokens.access_token` (and `account_id`) from `~/.codex/auth.json`.
- Every request carrying a login goes through `TokenRedirectGuard`, an ephemeral `URLSession` whose delegate refuses a redirect to another host or to anything but https (`RedirectPolicy`).

### Usage limits (`UsagePoller`, `UsageLimits`)

- Claude: `GET https://api.anthropic.com/api/oauth/usage` (header `anthropic-beta: oauth-2025-04-20`; what `/usage` in Claude Code shows): the 5-hour session, the week, and per-model weekly limits. Codex: `GET https://chatgpt.com/backend-api/wham/usage` (what `/status` in Codex shows): 5-hour and week.
- Polled once a minute, and when the list opens if the numbers are older than 20 s. Each provider is asked at most once a minute. A 429 backs off 2, 4, 8, 16 then 30 minutes (or the server's Retry-After if longer). Any other 4xx except 401/403 backs off 30 minutes. A refused login is tried again at the normal pace, since the owning tool renews it on its own.
- `liveFetchAllowed` gates every login read and request. While it is false the poller drops any remembered login. Codex's fallback, the limits Codex last wrote into its own session logs (`~/.codex/sessions/YYYY/MM/DD/*.jsonl`, `"rate_limits"`), is local and runs only while **Show usage limits** and the Codex source are both on. Turning usage limits off leaves local session tracking independent.
- Why the last live fetch failed (`UsageFailure`: no login, keychain unavailable, an HTTP status, an unrecognized response, offline) is shown in the meter's hover text.
- The footer lines meters up in columns, turns them orange at 75% and red at 90%, dims numbers older than 10 minutes, and replaces a used-up limit's bar with a clock and the time to its reset (`2h 14m`, or a weekday when a day or more away).

### Cloud sessions (`CloudPoller`, `CloudSessions`)

- `GET https://api.anthropic.com/v1/code/sessions?limit=100` with the same Claude logins, plus `anthropic-version` and `x-organization-uuid` (from `~/.claude.json`, `oauthAccount.organizationUuid`).
- Every 1 s while a cloud session is working or waiting, every 10 s otherwise. Failures back off up to a minute and a 429's Retry-After is honored (`CloudPollSchedule`). After 5 consecutive 404/410 answers polling stops with "Cloud sessions unavailable: the API may have changed." until the source is turned off and on.
- Rows appear once a session runs or has activity after following started; archiving a session removes its row. Remote Control ("bridge") sessions are skipped, since they run on this Mac and hooks already report them.

### Update check (`UpdateChecker`)

`GET https://api.github.com/repos/<AGRepository>/releases/latest` (the repository comes from the `AGRepository` key in Info.plist) with an ephemeral session, `Accept: application/vnd.github+json` and `User-Agent: AgentGlance/<version>`. At most once per 24 hours, the first about 60 s after launch, plus **Check for Updates…**. Versions are compared with `AppVersion`, which ignores `-suffix` and `+build` parts. A newer release shows the "Update available" menu item, which opens the release page. There is no in-place updater.

## Consent and settings

- First run (`hooksConsentAsked` false) shows one dialog with checkboxes for Claude Code, Codex, usage limits, cloud sessions and update checks. **Not now** records every option off and writes no files. The flag is set only after a button is chosen.
- Installs from before this dialog existed keep their behaviour: usage meters on, cloud as stored, update checks on. The new settings default differently depending on whether the key exists.
- Credentialed work (usage fetches, cloud polling, using `CLAUDE_CODE_OAUTH_TOKEN` from a Claude Code process's environment as a login) starts only when consent is recorded and the matching setting is on. The session-id lookup (`SessionProcesses`) reads Claude Code processes' environment at any time, but keeps only the variables it needs (`CLAUDE_CODE_HOST_SESSION_ID`); tokens are taken from it only by the credentialed code above.

## App location

`AppLocation.isTranslocated` (the path contains `/AppTranslocation/`) and `isInApplications` (`/Applications` or `~/Applications`, subfolders included). When the app runs translocated or outside an Applications folder it suggests moving it ("Move Agent Glance to Applications", Quit / Continue Anyway). Hooks work either way thanks to the stable helper; the move is about Launch at login and permission grants sticking.

## Look

The panel is a borderless, non-activating `NSPanel` at floating level on every Space, so it never takes keyboard focus. Its surface is Apple's Liquid Glass (`NSGlassEffectView`) in the one preset that stays glossy while the window is inactive, which this panel always is. That preset is private, set through a checked runtime call (`GlassVariant.swift`, adapted from LiquidGlassEffects, MIT). The panel inherits the macOS appearance. When it changes, SwiftUI updates the text and meters, and AppKit refreshes the glass and dot layers. A window-server blur under the glass and a translucent white or black face over it keep text readable over other windows. `BackgroundCursor` sets the undocumented `SetsCursorInBackground` connection property so resize cursors work while another app is in front.

All three private calls are made only when `PrivateAPIPolicy.allowedHere`: macOS major version 26 (the version they were tested on) and the `plainGlass` default is false. Otherwise the panel is the public `NSGlassEffectView` under the same translucent face.

All text is the system font at one size (14 pt) and one weight (470, between regular and medium), with fixed-width digits. Hierarchy comes from opacity alone.

## Build and release

- `scripts/toolchain.sh` (sourced by the other scripts) uses the Command Line Tools only when `DEVELOPER_DIR` is unset and `xcode-select` points at them or at a missing Xcode. `scripts/test.sh` adds the Command Line Tools' Swift Testing `-F`/`-rpath` flags only in that case.
- `scripts/bundle.sh [--release] [--install]` builds `build/Agent Glance.app`. It stamps the copied Info.plist (VERSION env, else the latest git tag, else the plist; BUILD env, else the commit count; `AGGitCommit`), copies `AppIcon.icns`, `LICENSE` and `THIRD_PARTY_NOTICES.md` into Resources, and signs inside-out without `--deep`: the hook first (identifier `com.agentglance.hook`), then the app with `Resources/AgentGlance.entitlements` (microphone only). Hardened runtime always; a secure timestamp only for a Developer ID. `UNIVERSAL=1` builds arm64 and x86_64 separately and joins them with `lipo`. `--release` refuses ad hoc signing.
- `scripts/release.sh VERSION [--publish]` runs the tests, builds a universal release, zips it with `ditto` to `dist/AgentGlance-<version>.zip` with a `.sha256`, and notarizes and staples it when the identity is a Developer ID and notary credentials are set. Only with `--publish` does it create a draft GitHub release.
- `swift scripts/make-icon.swift` regenerates `Resources/AppIcon.icns`.
- CI (`.github/workflows/ci.yml`) runs the tests and a universal bundle on macOS 26. The release workflow (`.github/workflows/release.yml`) runs on `v*` tags.

The bundle id is `com.agentglance.app` and must not change: macOS keys the Accessibility and Microphone grants and the preferences to it.

## Source map

| File | Role |
| --- | --- |
| `Sources/agent-glance-hook/main.swift` | The hook helper |
| `AgentGlanceCore/HookInstaller.swift`, `HookHelper.swift`, `Paths.swift` | Hook entries, the stable helper copy, the support folder and single-instance lock |
| `AgentGlanceCore/EventSocketServer.swift`, `HookEvent.swift` | The socket and event decoding |
| `AgentGlanceCore/Session.swift`, `SessionStore.swift` | The row model and state machine |
| `AgentGlanceCore/TranscriptSignals.swift`, `TranscriptWatchers.swift`, `TranscriptPreview.swift`, `BackgroundTasks.swift` | Reading transcripts and processes |
| `AgentGlanceCore/Titles.swift`, `DeepLinks.swift` | Titles, Claude app session records, deep links |
| `AgentGlanceCore/SessionHosting.swift`, `DeliveryPlan.swift`, `SystemSafety.swift` | Focus routing, delivery decisions, clipboard and private-API policy, permission texts |
| `AgentGlanceCore/UsageLimits.swift`, `CloudSessions.swift`, `Persistence.swift` | Usage and cloud parsing and pacing, saved state |
| `AgentGlanceCore/AppLocation.swift`, `AppVersion.swift` | Translocation check, version comparison |
| `AgentGlance/AppDelegate.swift`, `AppModel.swift`, `StatusItemController.swift` | App lifecycle, consent, hooks, the menu |
| `AgentGlance/SessionFocuser.swift`, `ClaudePopout.swift`, `MessageSender.swift`, `Dictation.swift` | Opening sessions, the pop-out, delivery, speech |
| `AgentGlance/UsagePoller.swift`, `CloudPoller.swift` | Network clients and logins |
| `AgentGlance/FloatingPanel.swift`, `Views/` | The panel and its views |
