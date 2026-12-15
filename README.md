# Agent Glance

A small floating panel for macOS that shows every Claude Code and Codex session at a glance: which ones are working, which need your permission or an answer, and which are done.

![Agent Glance](docs/images/panel.png)

## What it shows

Each session is one row with a colored dot, its title and a short status line.

| Dot | Meaning |
| --- | --- |
| Blue, pulsing | Working |
| Red | Needs your permission (a command or tool call is waiting for approval) |
| Yellow | Waiting on you (the agent asked a question, or finished a turn that needs your input) |
| Green | Done. A session whose process has gone shows `Ended`. |
| Hollow gray ring | Stopped without finishing: `Limit · 2h 13m` counts down to when a used-up plan limit resets, or `Stopped by an error` |

The menu bar icon shows the same dots for up to five sessions. Rows stay until you close them (point at the dot, then click ×) or the Mac restarts.

## Requirements

- macOS 26 Tahoe or later.
- A Mac with Apple Silicon. Release builds are universal, so they also run on Intel Macs, but that is untested.
- At least one of:
  - **Claude Code**: the Claude desktop app, the `claude` CLI, and (optionally) Claude Code sessions running in the cloud.
  - **Codex**: the Codex desktop app. The Codex CLI reads the same hooks file, so its sessions should show up too, but that is untested.

## Install

1. Download `AgentGlance-x.y.z.zip` from the [latest release](https://github.com/davidbergman256/agent-glance/releases/latest).
2. Unzip it and drag **Agent Glance** into your **Applications** folder *before* opening it. An app opened straight from Downloads runs from a temporary, read-only copy (macOS "App Translocation"); Agent Glance notices that and asks you to move it.
3. Open it from Applications.

**If macOS won't open it** with a message that it "can't verify the developer" or that Apple "could not verify 'Agent Glance' is free of malware". This happens when a release isn't notarized by Apple. Whether a release is notarized depends on how it was built, so you may or may not see this. To open it anyway:

- Try to open the app once and close the message with **Done** (not **Move to Trash**). Then open **System Settings → Privacy & Security**, scroll down to the message about Agent Glance and click **Open Anyway**, then confirm. The button only appears after that first try. Or:
- Remove the quarantine flag in Terminal, then open the app normally:

  ```sh
  xattr -dr com.apple.quarantine "/Applications/Agent Glance.app"
  ```

Only do this for a download you got from this repository's Releases page.

## First run

1. **Choose what to connect.** One dialog asks what Agent Glance may do. Nothing is changed until you click **Continue**:
   - **Claude Code**: adds Agent Glance's hooks to `~/.claude/settings.json`. Checked if Claude Code or the Claude app is found on this Mac.
   - **Codex**: adds hooks to `~/.codex/hooks.json`. Checked if Codex is found.
   - **Show plan usage limits** (off by default): reads your Claude and Codex logins on this Mac and asks `api.anthropic.com` and `chatgpt.com` for your plan usage. These are unofficial endpoints.
   - **Follow Claude cloud sessions** (off by default): reads your Claude login and asks `api.anthropic.com` for your cloud sessions.
   - **Check for updates** (on by default): asks GitHub once a day whether there is a newer release.

   **Not now** records that every option is off and writes no files. You can turn each one on later from the menu bar menu.
2. **Codex asks you to trust the hooks.** Codex asks once whether to trust the new hooks. Approve them, or Codex sessions won't appear. Until the first event arrives, the menu shows "No events yet — approve the hooks in Codex".
3. **Accessibility** is needed for two things only: typing dictated text into a session, and ⌘-click (pop-out window). macOS asks the first time you use one of them. If Agent Glance is already switched on in System Settings → Privacy & Security → Accessibility but it still doesn't work, remove it from the list (−) and add it again. This is common after an update.
4. **Microphone**: macOS asks the first time you click a mic button. The first dictation may also download Apple's on-device speech model.

## Using it

- **The panel** floats above other windows on every Space and never takes keyboard focus from the app you're using. Drag it wherever you like. In **Compact view** (menu, on by default) it rests as a small pill of dots and opens while the pointer is over it; click an empty spot in the open list to switch compact view on or off. Drag the list's right edge to make it wider.
- **Preview**: point at a row's status text to see the agent's latest words. On a red or yellow row it also shows the full command or question and its choices.
- **Click a row** to open that session: Claude desktop sessions open in the Claude app, Codex threads in Codex, and cloud sessions in the Claude app (or on claude.ai if the app isn't installed). A session running in a terminal or editor (a `claude` CLI or Codex CLI session, for example) brings that app to the front instead, even when the desktop app could show the session, but Agent Glance can't pick the exact tab or pane.
- **⌘-click a Claude row** to open the session in the Claude app's own pop-out window, pinned on top of everything. This drives the Claude app through Accessibility, so it needs the Claude app in English with its sidebar showing. Codex rows open normally.
- **Dictation**: click a row's mic and speak. Press Return (or click the mic again) to send, Esc to cancel. Agent Glance opens the session, checks that it is in front with its message box focused, then pastes your text and presses Return. If it can't confirm that, the text goes to the clipboard instead, with a notice saying where to paste it. Your clipboard is put back after sending. The mic on the compact pill dictates into the session that most recently needed you.
- **Usage limits** (optional): the bottom of the open list shows your plan limits: Claude's 5-hour, weekly and per-model weekly limits, and Codex's 5-hour and weekly limits. Meters turn orange at 75% and red at 90%. A used-up limit shows the time until it resets. Point at a meter for its exact reset time, and for the reason if the last refresh failed. Numbers older than 10 minutes are dimmed.
- **Cloud sessions** (optional): Claude Code sessions running on Anthropic's servers appear as rows once they run or have activity. Archiving a session removes its row.

### Keyboard shortcuts

| Keys | Action |
| --- | --- |
| ⌥⌘A | Show or hide the panel |
| ⌥⌘N | Open the session that has waited on you longest. Press again within a minute for the next one. With nothing waiting, opens the latest finished session. |
| ⌘-click a row | Open a Claude session in its own pinned window |
| Return | While dictating: send |
| Esc | While dictating: cancel |

⌥⌘A and ⌥⌘N work from any app. Turn them off with **Keyboard shortcuts** in the menu. Return and Esc are only taken over while you are dictating.

### The menu

Click the dots in the menu bar for:

- **Update available: Agent Glance X.Y.Z…** (only when there is one), **Show panel** / **Hide panel**, **Jump to next waiting session**, **Compact view**.
- **Sources**: Claude Code, Codex and Claude Code · Cloud, each with a status line such as "Last event 3 min ago", "No events yet" or "Hooks need repair — click to fix". Click a source to turn it on or off. Turning Claude Code or Codex off removes its hooks.
- **Show usage limits**.
- **Permissions**: whether Accessibility and Microphone are allowed, with a shortcut to the right System Settings pane when they aren't.
- **Launch at login**, **Keyboard shortcuts**, **Check for updates automatically**.
- **About Agent Glance**, **Check for Updates…**, **Copy Debug Info**, **Report an Issue…**, **Uninstall Agent Glance…**, **Quit**.

## Privacy and network

Agent Glance has no telemetry, no analytics and no account. It runs entirely on your Mac except for the requests listed below.

**What it reads**

- `~/.claude/settings.json` and `~/.codex/hooks.json`, to add and check its hooks.
- The hook events Claude Code and Codex send it through a local socket: session id, working folder, prompts, tool names and inputs, and the agent's messages.
- The session transcripts those events point to (for previews, and to notice turns that end without a hook, such as pressing Esc).
- The Claude app's session records in `~/Library/Application Support/Claude/claude-code-sessions/` (titles, and whether a finished session waits on you).
- `~/.codex/session_index.jsonl` (Codex thread titles) and, only with **Show usage limits** on, `~/.codex/sessions/` (the plan limits Codex last wrote to its own logs).
- The list of running processes, to notice when an agent process exits. For Claude Code processes, also their arguments and, from their environment, only the variables needed to match them to their sessions (the session id the Claude app puts there). A login found in that environment is only used as described in the next point.
- Only when **Show usage limits** or **Follow Claude cloud sessions** is on: your Claude login, from the keychain item `Claude Code-credentials` that the `claude` CLI keeps, or from the environment of Claude Code processes the Claude app starts. For usage limits, also the Codex login in `~/.codex/auth.json`. For cloud sessions, also your organization id from `~/.claude.json`.

**What it writes**

- Hook entries in `~/.claude/settings.json` and `~/.codex/hooks.json`. They are recognized by their command containing `agent-glance-hook`. Only those entries change in content, but the file is written back as formatted JSON with sorted keys, so its layout and key order may change. Before the first change, a copy of the file is saved next to it as `settings.json.agentglance-bak` / `hooks.json.agentglance-bak`. If the settings file is a symlink (for example into a dotfiles repo), the file it points to is edited, the link stays, and the backup is saved next to the file the link points to (inside your dotfiles repo, say), so ignore or delete it there; settings files can hold API keys.
- `~/Library/Application Support/AgentGlance/` (readable only by you): `bin/agent-glance-hook` (the small program the hooks run), `events.sock`, `instance.lock`, `sessions.json` (your rows, kept until the Mac restarts) and `usage.json` (the last usage numbers).
- Its preferences (`defaults` domain `com.agentglance.app`) and, if you turn it on, a login item.
- The clipboard, briefly, while it pastes dictated text. The text is marked so clipboard managers don't keep it, and your previous clipboard is put back unless you copied something else in the meantime. A password manager's concealed item is never read or written back.

**Which servers it contacts, and when**

| Host | When | Why |
| --- | --- | --- |
| `api.anthropic.com` | Only with **Show usage limits** or **Follow Claude cloud sessions** on | Claude plan usage (`/api/oauth/usage`, what `/usage` in Claude Code shows) and the cloud session list (`/v1/code/sessions`) |
| `chatgpt.com` | Only with **Show usage limits** and the Codex source on | Codex plan usage (`/backend-api/wham/usage`, what `/status` in Codex shows) |
| `api.github.com` | With **Check for updates automatically** on (the default): at most once a day, and when you choose **Check for Updates…** | Reads the latest release of this repository. The request carries no identifiers, only the app's version in its User-Agent. |

Opening a cloud session without the Claude app installed, **Update available**, and **Report an Issue…** open pages in your browser.

**Logins.** Agent Glance borrows the logins Claude Code and Codex already keep on your Mac, read-only. It never refreshes, writes or saves them to disk, keeps them only in memory while it uses them, and sends each only to the service that issued it: the Claude login to `api.anthropic.com`, the Codex login to `chatgpt.com`. A redirect to any other host is refused.

**Dictation** runs on your Mac with Apple's speech recognition. Audio never leaves the Mac, and the microphone is on only while you are dictating.

**Not affiliated.** Agent Glance is an independent project. It is not affiliated with, endorsed by or supported by Anthropic or OpenAI. It relies on undocumented interfaces of Claude Code, the Claude app and Codex (hook payloads, session files, deep links and the usage and cloud endpoints), so an update to those apps can break parts of it without warning.

## Troubleshooting

**No rows appear.** Open the menu and look at the line under each source. "Hooks need repair — click to fix" means the hook entries are missing or out of date: click it. "No events yet" means no session has reported anything since the hooks were installed: send a prompt in a session. A `claude` CLI session that was already running may need to be restarted to pick up the new hooks. Agent Glance must be running to see events; anything that happens while it is quit is missed until the session's next event.

**Codex rows are missing.** Codex only runs hooks you have trusted. Start a Codex session and approve the hooks when Codex asks. Codex remembers trust by each hook's position in `~/.codex/hooks.json`, so reordering that file by hand makes it ask again.

**Clicking a terminal session opens the terminal, not the tab.** That is a known limit: Agent Glance can bring the terminal app forward but can't pick the tab or pane. Sessions inside tmux, screen or ssh can't be traced to a window at all. Dictated text for such a session is copied for you to paste.

**⌘-click opens the session normally instead of a pinned window.** The pop-out needs Accessibility, and it finds Claude's controls by their English labels in the sidebar: use the Claude app in English with its sidebar showing. The notice in the panel says which part failed.

**Dictation or ⌘-click stopped working after an update.** macOS ties the Accessibility grant to the app's signature. Open System Settings → Privacy & Security → Accessibility, remove Agent Glance (−) and add it again. Do the same under Microphone if needed.

**A keychain dialog mentions `security`.** With usage limits or cloud sessions on, Agent Glance reads the Claude CLI's login through Apple's `/usr/bin/security` tool, the same way the CLI itself does, so the dialog names that tool. Allow it to use the login. If you deny it, Agent Glance stops asking the keychain until you turn **Show usage limits** or **Claude Code · Cloud** (under Sources) off and on again. Other keychain failures, such as a timeout, are retried on their own after 20 minutes.

**"Couldn't update Claude Code settings: ~/.claude/settings.json isn't valid JSON."** (or the same for Codex and `~/.codex/hooks.json`). Agent Glance refuses to edit a settings file it can't parse rather than risk overwriting it. Fix the JSON (for example with `jq . ~/.claude/settings.json` to find the error), then click the source in the menu. This also appears for valid JSON when `hooks` isn't an object or one of its events isn't a list, which `jq` won't flag: fix or remove that entry. The copy from before Agent Glance's first change is next to the file (or next to the file a symlink points to) as `.agentglance-bak`.

**The panel looks wrong or glitches.** On macOS 26 the panel uses a few private system interfaces for its glass look, the blur under it, and pointer shapes over it while another app is in front. To use only public APIs:

```sh
defaults write com.agentglance.app plainGlass -bool true
```

then quit and reopen Agent Glance. On macOS versions other than 26 this is automatic.

**Reporting a problem.** Choose **Copy Debug Info** in the menu (it contains versions, settings and permission states, never logins, session titles, folders or prompts), then **Report an Issue…** and paste it into the form.

## Updating

When a newer release exists, the menu shows **Update available: Agent Glance X.Y.Z…**, which opens its release page. **Check for Updates…** checks right away. To update, download the new zip, quit Agent Glance (menu → Quit), replace the app in Applications and open it again.

Your hooks don't change on update, because they point at the helper copy in Application Support rather than into the app, so Codex won't ask you to trust them again. macOS keeps the Accessibility and Microphone grants when the new release is signed with the same identity as the old one. If dictation or ⌘-click stop working after an update, see Troubleshooting.

## Uninstall

Choose **Uninstall Agent Glance…** in the menu. It removes the hooks from both settings files, removes the login item, deletes `~/Library/Application Support/AgentGlance` and the app's preferences, moves the app to the Trash and quits. It leaves the `.agentglance-bak` backups next to your settings files (for a symlinked file, next to the file the link points to); delete them yourself if you don't need them. To also clear the privacy grants:

```sh
tccutil reset All com.agentglance.app
```

**By hand** (if the app is already gone): quit Agent Glance, then remove every hook entry whose command contains `agent-glance-hook`. This uses `jq`, which comes with macOS:

```sh
strip_agent_glance() {
  tmp=$(mktemp) &&
  jq 'if .hooks then .hooks |= (map_values(map(.hooks |= map(select((.command // "") | contains("agent-glance-hook") | not)) | select(.hooks | length > 0))) | with_entries(select(.value | length > 0))) else . end' "$1" > "$tmp" &&
  cat "$tmp" > "$1" && rm "$tmp"
}
strip_agent_glance ~/.claude/settings.json
strip_agent_glance ~/.codex/hooks.json

rm -rf ~/Library/Application\ Support/AgentGlance
defaults delete com.agentglance.app
tccutil reset All com.agentglance.app
rm -rf "/Applications/Agent Glance.app"
```

`cat > file` keeps a symlinked settings file a symlink. Codex may keep a few `[hooks.state…]` trust entries in `~/.codex/config.toml`; they are harmless. If **Launch at login** was on, also remove Agent Glance under System Settings → General → Login Items.

## Build from source

You need macOS 26 and either the Command Line Tools (`xcode-select --install`) or Xcode 26. There are no third-party dependencies.

```sh
scripts/test.sh               # run the tests (use this, not bare `swift test`)
scripts/bundle.sh --install   # build "build/Agent Glance.app" and copy it to ~/Applications
UNIVERSAL=1 scripts/bundle.sh # arm64 + x86_64
```

A build you made installs the same hooks as a downloaded release. They all run the one helper at `~/Library/Application Support/AgentGlance/bin/agent-glance-hook`, and every build copies its own helper over that file when it starts, so the most recently launched Agent Glance decides which helper runs. Only one copy of Agent Glance runs at a time.

`bundle.sh` signs with the first identity it finds: `$SIGN_IDENTITY`, then a "Developer ID Application" certificate, then a certificate named **Agent Glance Dev**, then ad hoc. An ad hoc signature changes on every build, so macOS forgets the Accessibility and Microphone grants each time. If you rebuild often, create a self-signed code-signing certificate named "Agent Glance Dev" in Keychain Access (Certificate Assistant → Create a Certificate, type Code Signing) so the grants stick.

Releases are made with `scripts/release.sh VERSION [--publish]`, and by the release workflow when a `v*` tag is pushed. See [CONTRIBUTING.md](CONTRIBUTING.md) for details, and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the app works inside.

## License and acknowledgements

MIT, see [LICENSE](LICENSE).

The panel's glass preset is selected with code adapted from [LiquidGlassEffects](https://github.com/HoYeonPark1221/LiquidGlassEffects) (MIT). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Claude and Claude Code are trademarks of Anthropic. Codex and ChatGPT are trademarks of OpenAI.
