# Changelog

All notable changes to Agent Glance are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

Getting Agent Glance ready for anyone to download and use.

### Added

- Downloadable, signed releases on GitHub (universal: Apple Silicon and Intel), with an app icon.
- A first-run dialog that asks what to connect: Claude Code, Codex, plan usage limits, Claude cloud sessions and update checks. Usage limits and cloud sessions are off unless you turn them on. "Not now" writes nothing.
- An update check: at most once a day from GitHub (can be turned off), plus **Check for Updates…**. A newer release shows **Update available** in the menu.
- Menu items: per-source status ("Last event 3 min ago", "No events yet", "Hooks need repair — click to fix"), **Show usage limits**, Accessibility and Microphone status with a link to System Settings, **Keyboard shortcuts** on/off, **About Agent Glance**, **Copy Debug Info**, **Report an Issue…** and **Uninstall Agent Glance…**.
- A warning when the app runs from Downloads or another place outside Applications, asking you to move it.
- Opening a second copy shows the running copy's panel and tells you when the two differ in version or location.
- Point at a usage meter to see why its last refresh failed.
- `defaults write com.agentglance.app plainGlass -bool true` turns off the private glass and blur effects.
- README for users, docs/ARCHITECTURE.md, CONTRIBUTING.md, SECURITY.md, and issue and pull request templates.

### Changed

- The hooks now run a copy of the helper in `~/Library/Application Support/AgentGlance/bin`, so moving or updating the app no longer breaks them or makes Codex ask to trust them again.
- Hook installation keeps the order of your own hooks, writes nothing when nothing changes (when it does write, the file is reformatted with sorted keys), keeps symlinked settings files as symlinks, and refuses to touch a file it doesn't understand.
- Clicking a session that runs in a terminal or editor (including Codex CLI sessions) now brings that terminal forward instead of the Claude or Codex desktop app, and says it can't pick the tab instead of claiming it opened the session. Because the exact tab can't be checked, text dictated to such a session is copied for you to paste.
- ⌘-click explains why a pop-out failed (Claude not running, Accessibility missing, controls not found).
- Cloud sessions are checked every 10 s when none is busy (was 3 s), and checking stops if the endpoint seems to be gone.
- Usage requests back off for 30 minutes after an error that retrying won't fix.
- `~/Library/Application Support/AgentGlance` is now readable only by you.

### Security

- Logins are only read after you agree, and a request carrying one refuses redirects to other hosts.
- A denied or cancelled keychain prompt isn't repeated until you turn usage limits or cloud sessions off and on again. Other keychain failures (a locked keychain, a timeout) are retried after a pause.
- Dictated text is pasted through the clipboard as a transient item that clipboard managers skip, and a password manager's clipboard item is never read or written back.

## 0.1.0 - 2026-12-14

First working version, built from source; not published as a release.

- A floating glass panel and menu bar dots showing every Claude Code (Claude app, CLI and cloud) and Codex (Codex app) session: working, needs permission, waiting on you, done, ended, or stopped by a usage limit with a countdown to the reset.
- Rows stay until closed or the Mac restarts, with real titles from the apps, subagent and background-task counts, and a preview of the agent's latest words and the pending question or command.
- Click to open a session, ⌘-click to open a Claude session in its own pinned window, ⌥⌘A to show or hide the panel and ⌥⌘N to jump to the next session waiting on you.
- On-device dictation into a session, sent only when the session is verified to be in front.
- Claude and Codex plan usage limits at the bottom of the list.
- Compact view, adjustable width.

[Unreleased]: https://github.com/davidbergman256/agent-glance/commits/main
