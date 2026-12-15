# Agent Glance

macOS menu-bar app showing the state of every Claude Code (Claude desktop app, CLI and cloud) and Codex (Codex desktop app) session. Rows stay until you close them (hover the dot → ×) or the Mac restarts. Click a row to open that session; ⌘-click a Claude row to open it in the Claude app's own pop-out window, pinned on top of everything. The row's mic dictates a message into it. Point at a row's status text and it opens downward (and stays open while the pointer is on the preview) to show the agent's latest words (and, on a red or yellow row, the full command or question with its choices). ⌥⌘A toggles the panel; ⌥⌘N opens the session that has waited on you longest, and pressed again within a minute moves on to the next waiting one (with nothing waiting, the latest finished one).

## Install

macOS 26+, Apple Silicon, Command Line Tools (no Xcode).

```bash
scripts/test.sh               # not bare `swift test`: adds CLT Swift Testing paths
scripts/bundle.sh --install   # → ~/Applications/Agent Glance.app
open ~/Applications/Agent\ Glance.app
```

`bundle.sh` signs with keychain identity `Agent Glance Dev` if present, else ad hoc. Ad hoc loses the Accessibility grant on every rebuild, so create that self-signed code-signing cert if you'll rebuild.

User must: click **Connect** on first launch; approve Codex's one-time hook-trust prompt (or Codex sessions won't show); grant Accessibility (for dictation and ⌘-click), then relaunch; allow the mic on first dictation.

## Internals

- Hooks: entries whose command contains `agent-glance-hook` in `~/.claude/settings.json` and `~/.codex/hooks.json`. Nothing else in those files is touched; first install saves `<file>.agentglance-bak`.
- The hook command is an absolute path into the app bundle. After moving the app, toggle each source off/on in the menu.
- Hook → app via `~/Library/Application Support/AgentGlance/events.sock`, with the agent process that ran it (the nearest ancestor that isn't a shell). Hook prints nothing, always exits 0, reads all of stdin and forwards payloads up to 8 MB. Only one copy of the app runs at a time (`instance.lock`), so a second build can't take over the socket.
- Rows are saved to `~/Library/Application Support/AgentGlance/sessions.json` and reloaded on launch; the file is ignored once the Mac's boot time changes. Rows are read one by one, so one that can't be read (say, from a newer build) is dropped alone; a file that can't be read at all is kept as `sessions.unreadable.json`. A row that is still working or waiting when its agent process exits (window closed, crash, killed, or the app wasn't running when it ended) shows `Ended`. Every 2 s the app re-reads changed transcripts of quiet working rows to catch turns that ended or were stopped (Esc, denied permission) without a hook reaching it. A finished turn that ends on a question to you (the Claude app's closing question with buttons, or its summary saying it is blocked on you) turns the row yellow with what it needs; the app reads this from the Claude app's session record, since no hook reports it. While subagents run, the row says how many ("5 subagents") instead of whichever tool one of them just used, and a permission one of them asks for keeps the row red while the others carry on, until that tool call itself runs. When a turn ends with background work still running (async subagents, background commands), the row stays working ("3 subagents", "2 tasks in background") until Claude Code writes each task's completion notice, or the session's process exits. A turn that stops because the plan's usage limit ran out (Codex writes it to its session log and sends no hook; Claude Code ends the turn on its own "You've hit your limit" entry) shows a hollow gray dot, a dimmed title and `Limit · 2h 13m` counting down to the reset; one that stops on another error shows `Stopped by an error`. Titles and renames are picked up through FSEvents on the Claude app's session records and Codex's `session_index.jsonl`.
- Usage limits: the open list ends with your plan limits for each provider: Claude's 5-hour session, week and per-model week (`api.anthropic.com/api/oauth/usage`, what Claude Code's `/usage` shows) and Codex's 5-hour and week (`chatgpt.com/backend-api/wham/usage`, what Codex's `/status` shows). Fetched once a minute (Claude at most once a minute, backing off up to 30 minutes when its endpoint rate-limits; and when the list opens, if older than 20 s) with each tool's own saved login, read-only: for Claude, the claude CLI's keychain login while it is current, else the login the Claude app passes to the Claude Code processes it runs (the app keeps that one fresh). The last numbers are kept in `usage.json` so they survive a relaunch; numbers older than 10 minutes, or the ones Codex last wrote to its session logs when its request fails, are shown dimmed. Meters line up in columns, turn orange at 75% and red at 90%; a used-up limit shows a clock and the time to its reset in place of its bar and number (`2h 14m`, or the weekday such as `Tue` when it is a day or more away). Hover a meter for its exact reset time.
- Cloud sessions: polled every 1 s while one works (3 s otherwise, backing off on errors) from `GET api.anthropic.com/v1/code/sessions` with the same logins as the usage meters (read-only, never renewed or written; the keychain and process table are read again only when the login in use is refused). Shown once they run or have activity after cloud following started; archiving a session removes its row.
- ⌘-click (`ClaudePopout.swift`): macOS lets only the app that owns a window keep it on top, and the Claude app has no link that opens a session popped out. So Agent Glance drives the Claude app through Accessibility: the session's menu → Open in → New window, then the new window's "Keep window on top" pin. Keys are sent to the Claude app only, and only while the menu item or pin they are meant for has the keyboard focus there. A session missing from Claude's sidebar is first opened in the main window and popped out from there. The session is found by its title and the controls by their English labels; when one is missing, the session opens the normal way and a notice says why. A Codex row opens in Codex with a notice: its controls did not respond to Accessibility when tested.
- Look: the panel is Apple's Liquid Glass (`NSGlassEffectView`) in its one preset that stays glossy while the window is inactive, which this panel always is. That preset is private API, set through a checked runtime call (`GlassVariant.swift`, adapted from LiquidGlassEffects, MIT); if the call is unavailable the standard glass is used. A blur under the glass and a dark face over it keep text readable over any window. All text is the system font at one size, at a weight between regular and medium.
- Tested app behaviour: `docs/spike-findings.md`.

## Uninstall

Menu → Sources → turn both off (removes hooks), quit, then:

```bash
rm -rf ~/Applications/Agent\ Glance.app ~/Library/Application\ Support/AgentGlance
```

MIT.
