# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), [SemVer](https://semver.org/).

## Unreleased

First public release.

### Added

- Codex Cloud tasks, followed like Claude's cloud sessions.
- Signed universal release builds, app icon, CI and a release workflow.
- First-run consent dialog. Usage limits and cloud sessions are opt-in; "Not now" writes no hooks or files.
- Daily GitHub update check (optional), plus Check for Updates….
- Menu: per-source hook health with one-click repair, Show usage limits, permission status, Keyboard shortcuts toggle, About, Copy Debug Info, Report an Issue…, Uninstall….
- A warning when the app runs from outside Applications or translocated.
- A second launch shows the running copy's panel.
- Usage meters show why the last refresh failed; `plainGlass` defaults key.

### Changed

- One list without headings: each row shows its app's logo in the color of its state, and a small cloud when it runs there.
- Symbols are black and white until a session needs you: red for a permission, yellow for a question.
- Calmer layout: smaller statuses aligned right, and usage limits as numbers on one line.
- A cloud session that stopped on a limit or an error leaves the list after 30 minutes.
- Codex rows show what Codex is doing and turn yellow when it asks a question, read from its session log even when its hooks don't run.
- Hooks run a stable helper copy in `~/Library/Application Support/AgentGlance/bin`: moving, updating or trashing the app no longer breaks them.
- The hook installer keeps your hook order, skips no-op writes, follows symlinks, makes a backup first, and refuses files it can't read or parse.
- Terminal-hosted sessions (including the Codex CLI) bring their terminal forward.
- Cloud polling is every 10 s when idle (was 3 s) and stops if the endpoint disappears. Usage requests back off 30 min on non-retryable errors.

### Removed

- Dictation, and with it the microphone and speech recognition permissions.

### Security

- No logins are read before consent; token-carrying requests refuse cross-host redirects; only the needed environment variables are kept from other processes.
- A denied keychain prompt isn't repeated (other failures retry after 20 min).
- The support folder is 0700.

## 0.1.0 - 2026-12-14

Unpublished first version: panel and menu bar dots for Claude Code and Codex sessions, previews, click/⌘-click to open, ⌥⌘A/⌥⌘N, on-device dictation, plan usage meters, compact view.
