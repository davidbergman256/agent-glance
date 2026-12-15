# Spike findings — hooks and deep links (2026-11-06)

These findings come from logging every hook event in the Claude desktop app (Code tab) and the Codex desktop app, then triggering each case by hand.

## Claude Code (desktop app)

- **Where hooks come from:** hooks in `~/.claude/settings.json` fire in desktop sessions and are picked up live, with no restart needed.
- **Payload keys:** `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `permission_mode`, `prompt_id`, `effort`. Tool events add `tool_name`, `tool_use_id`, `tool_input` and, on `PostToolUse`, `tool_response`. Notifications add `notification_type` and `message`.
- **Event sequences:**
  - **Allow:** `PreToolUse` → `PermissionRequest` → `PostToolUse` → `Stop`.
  - **Deny:** `PreToolUse` → `PermissionRequest`, then **no further hook**. The transcript gets a `tool_result` with `is_error: true` and `toolUseResult: "User rejected tool use"`, then a user text entry starting `[Request interrupted by user`. Handled by watching the transcript while a row is red or yellow (`TranscriptSignals`).
  - **Question (`AskUserQuestion`):** `PreToolUse(AskUserQuestion)` → `PermissionRequest(AskUserQuestion)` → `Notification(permission_prompt, "Claude needs your permission to use AskUserQuestion")` → `PostToolUse(AskUserQuestion)` once you answer. A question must therefore never be shown as a permission prompt.
- **Session ids:** the hook's `session_id` is the CLI session id. The desktop session id (`local_<uuid>`) is in `~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_<uuid>.json`, whose `cliSessionId` field equals the hook's `session_id`.
- **Deep link:** `claude://claude.ai/epitaxy/local_<uuid>` switches the Claude window to exactly that session. Confirmed by hand.

## Codex (desktop app)

- **Where hooks come from:** `~/.codex/hooks.json`, in the same `{"hooks": {Event: [{matcher, hooks: [{type, command, timeout}]}]}}` shape. Codex asks you to trust new hooks and stores the trust in `~/.codex/config.toml` as `[hooks.state."<file>:<event>:<index>:0"]` with a `trusted_hash`. Trust is keyed by position, so changing the order of entries asks again.
- **Events seen:** `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse` and `Stop`. `PermissionRequest` wasn't observed because this Codex is set to `approval_policy = "never"`.
- **Payload keys:** `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `model`, `permission_mode` and `turn_id`. `UserPromptSubmit` adds `prompt`; `Stop` adds `last_assistant_message`.
- **Tool names:** the shell tool is `Bash`. The question tool is **`request_user_input_async`**, with `tool_input.questions[].title` and `.options`. It returns `{"accepted": true}` straight away, and the turn ends with `Stop` while the question card is still waiting. The row stays yellow (`Session.awaitingAnswer`) until the next prompt.
- **Session ids:** the hook's `session_id` is the thread id (for example `01a1b216-4632-7b80-84c3-a26990f6802f`).
- **Deep link:** `codex://threads/<thread id>` opens exactly that thread. Confirmed by hand.

## Consequences for the plan

- **Task 8:** focusing uses deep links for both apps, and no Accessibility sidebar walk is needed. For Claude, look up `local_<uuid>` from `cliSessionId` on demand and cache it.
- **Task 5:** `codexEvents` keeps `PermissionRequest`, because Codex supports it and it fires once approvals are turned on. `Notification` stays Claude-only.

## Pop-out and pin through Accessibility (2026-12-14)

These findings come from probing the Claude app (19.9903.1) and the Codex app (26.1002) from Agent Glance, which holds the Accessibility grant.

- **No link:** `claude://` has no route that opens an existing session in a pop-out window (`claude://code/new?window=new` covers new sessions only). `codex://threads/<id>` opens in the main window only.
- **Claude's web controls are readable:** sidebar rows carry an `AXPopUpButton` named `More options for <session title>`. A pop-out window has the session's title and an `AXCheckBox` named `Keep window on top`. Rows carry no session id, only the title.
- **`AXPress` does nothing on web controls:** it returns success and has no effect. Two things do work:
  - **`AXShowMenu`** on a row's button opens the row's menu with the keyboard focus on its first item, `Open in`. Right arrow opens the submenu (`Split view`, `New window`); Down and Return pick `New window`. The same button in the main window's header opens a menu that also starts with `Open in`.
  - **Setting `AXFocused`** on the pin and sending Space toggles it.
- **Keys:** sent with `CGEvent.postToPid` to the Claude app only. They go to whatever has the keyboard focus there, so each one is sent only after checking the focused element.
- **Proof of the pin:** the pin's state is not exposed. The window's level from `CGWindowListCopyWindowInfo` is: 0 normal, 3 pinned. The window is matched by its frame.
- **Timing:** about 0.7 s from the call to a pinned window.
- **Codex:** its strings include `Open in new window` and `Keep window on top`, but with Codex in the background its focused element read as none, and `AXPress`, `AXShowMenu` and setting focus on its `More actions` button opened nothing. Not pursued further.
