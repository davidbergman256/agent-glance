# Agent Glance

A floating macOS panel showing every Claude Code and Codex session: working, needs permission, waiting on you, done.

![Agent Glance](docs/images/panel.png)

Each row starts with its app's logo, Claude's burst or Codex's blossom, and a small cloud follows the title of a session running in the cloud. The logo's color is the state:

| Logo | Meaning |
| --- | --- |
| White, or black in light mode (pulsing) | Working |
| Red | Needs permission |
| Yellow | Waiting on you (question, or a turn that needs your input) |
| Gray | Done, with the session still open |
| Gray, title dimmed | Ended after the local session closed or its process exited |
| Gray, title dimmed, with a note | `Limit · 2h 13m` until a plan limit resets, or `Stopped by an error` |

Rows stay until you close them (hover the logo → ×) or the Mac restarts. A cloud session that stopped on a limit or an error leaves after 30 minutes.

## Install

Requires macOS 26+. Works with Claude Code (desktop app, CLI, cloud) and Codex (desktop app, cloud; the CLI uses the same hooks file, untested). Universal binary; Intel untested.

1. Download the zip from [Releases](https://github.com/davidbergman256/agent-glance/releases/latest) and move **Agent Glance.app** to `/Applications` before opening it.
2. If the release isn't notarized, macOS blocks the first open: use **Open Anyway** in System Settings → Privacy & Security, or `xattr -dr com.apple.quarantine "/Applications/Agent Glance.app"`.
3. On first launch, pick what to connect. Claude Code and Codex hooks are pre-selected when found; usage limits and cloud sessions are off by default; the update check is on. **Not now** writes no hooks or files and turns everything off, the update check included.
4. Approve the hooks when Codex asks. Grant Accessibility when prompted to use ⌘-click.

## Use

The panel and compact pill follow the Mac’s light or dark appearance automatically.

- **Click** a row to open the session (Claude app, Codex, or the terminal it runs in; the tab can't be picked).
- **Reopen** an ended session with the circular arrow beside its status. If the desktop link is unavailable, you can copy a resume command for a session with a valid UUID. Run it in the project folder.
- **⌘-click** a Claude row to pop it out into a pinned window (needs Accessibility and the Claude app in English with its sidebar showing).
- **Hover** the status text for the agent's latest words, or the full command/question on red and yellow rows.
- **Usage limits** (optional): Claude 5-hour/weekly/per-model and Codex 5-hour/weekly, at the bottom of the list.

| Keys | Action |
| --- | --- |
| ⌥⌘A | Show/hide the panel |
| ⌥⌘N | Jump to the session waiting longest (again within a minute: the next one) |

Everything else (sources and their hook health, permissions, launch at login, shortcuts, updates, Copy Debug Info, Uninstall) is in the menu bar menu.

## Privacy

No telemetry or account. Network use, all optional:

| Host | When |
| --- | --- |
| `api.anthropic.com` | Show usage limits is on and Claude Code is connected, or Follow cloud sessions is on |
| `chatgpt.com` | Show usage limits is on and Codex is connected |
| `codex-cloud-backend.chatgpt.com` | Follow cloud sessions is on and Codex is connected |
| `api.github.com` | Daily update check (on by default), or Check for Updates… |

- **Logins:** borrowed read-only from what Claude Code (keychain item `Claude Code-credentials`, or the Claude app's processes) and Codex (`~/.codex/auth.json`) already store. They're never saved, and each is sent only to its own provider. Nothing is read until you enable a feature that needs it.
- **Codex session tracking** reads turn changes from logs that Codex has open for writing under `~/.codex/sessions`, plus thread names from `~/.codex/session_index.jsonl`. This works locally when Codex is enabled, even with usage limits off.
- **Files it writes:**
  - its own entries in `~/.claude/settings.json` and `~/.codex/hooks.json`. The file is re-serialized with sorted keys, and the first change leaves a `.agentglance-bak` copy next to it (or next to a symlink's target).
  - `~/Library/Application Support/AgentGlance/` (mode 0700)
  - the `com.agentglance.app` defaults domain

Agent Glance is unofficial and not affiliated with Anthropic or OpenAI. It relies on undocumented hook payloads, session files and endpoints that may change. Details: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Troubleshooting

- **No rows:** check the source's status line in the menu ("Hooks need repair" → click it). Already-running CLI sessions may need a restart.
- **No Codex rows** — check that Codex is enabled in the menu. Active local threads should appear within a few seconds. Approve the hooks when Codex asks for permission so Agent Glance can also show tool and approval details.
- **⌘-click broke after an update:** remove Agent Glance from Privacy & Security → Accessibility and add it back.
- **"isn't valid JSON":** fix the settings file (also fires if `hooks` isn't an object or an event it hooks isn't a list).
- **Glass rendering issues:** `defaults write com.agentglance.app plainGlass -bool true`, then relaunch.
- **Bug reports:** menu → Copy Debug Info (no logins, session titles, prompts or project paths) → Report an Issue.

## Uninstall

Menu → **Uninstall Agent Glance…** removes the hooks, the login item, support files and preferences, then trashes the app. If the app is already gone, delete every hook entry whose command contains `agent-glance-hook` from both settings files, then `rm -rf ~/Library/Application\ Support/AgentGlance` and `defaults delete com.agentglance.app`.

## Build

```sh
scripts/test.sh               # not bare `swift test`
scripts/bundle.sh --install   # → ~/Applications/Agent Glance.app
```

Command Line Tools or Xcode 26; no dependencies. Signing, releases and internals: [CONTRIBUTING.md](CONTRIBUTING.md), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## License

MIT. Glass preset code adapted from [LiquidGlassEffects](https://github.com/HoYeonPark1221/LiquidGlassEffects) (MIT); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Claude is a trademark of Anthropic; Codex and ChatGPT of OpenAI.
