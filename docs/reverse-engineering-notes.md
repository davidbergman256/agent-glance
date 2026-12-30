# Reverse-engineering notes

Agent Glance depends on interfaces of Claude Code, the Claude app and Codex that are not documented as stable: hook payloads and their order, files those apps write, deep links, Accessibility labels and two usage endpoints. This file records what was observed, when, and with which versions, so that when one of them changes there is a record of what it used to be.

If you change code that depends on one of these, update the matching section (see [CONTRIBUTING.md](../CONTRIBUTING.md)). For how the app uses them, see [ARCHITECTURE.md](ARCHITECTURE.md).

## Hooks and deep links (2026-11-06)

These findings come from logging every hook event in the Claude desktop app (Code tab) and the Codex desktop app, then triggering each case by hand.

### Claude Code (desktop app)

- **Where hooks come from:** hooks in `~/.claude/settings.json` fire in desktop sessions and are picked up live, with no restart needed.
- **Payload keys:** `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `permission_mode`, `prompt_id`, `effort`. Tool events add `tool_name`, `tool_use_id`, `tool_input` and, on `PostToolUse`, `tool_response`. Notifications add `notification_type` and `message`.
- **Event sequences:**
  - **Allow:** `PreToolUse` → `PermissionRequest` → `PostToolUse` → `Stop`.
  - **Deny:** `PreToolUse` → `PermissionRequest`, then **no further hook**. The transcript gets a `tool_result` with `is_error: true` and `toolUseResult: "User rejected tool use"`, then a user text entry starting `[Request interrupted by user`. Handled by watching the transcript while a row is red or yellow (`TranscriptSignals`).
  - **Question (`AskUserQuestion`):** `PreToolUse(AskUserQuestion)` → `PermissionRequest(AskUserQuestion)` → `Notification(permission_prompt, "Claude needs your permission to use AskUserQuestion")` → `PostToolUse(AskUserQuestion)` once you answer. A question must therefore never be shown as a permission prompt.
- **Session ids:** the hook's `session_id` is the CLI session id. The desktop session id (`local_<uuid>`) is in `~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_<uuid>.json`, whose `cliSessionId` field equals the hook's `session_id`.
- **Deep link:** `claude://claude.ai/epitaxy/local_<uuid>` switches the Claude window to exactly that session. Confirmed by hand.

### Codex (desktop app)

- **Where hooks come from:** `~/.codex/hooks.json`, in the same `{"hooks": {Event: [{matcher, hooks: [{type, command, timeout}]}]}}` shape. Codex asks you to trust new hooks and stores the trust in `~/.codex/config.toml` as `[hooks.state."<file>:<event>:<index>:0"]` with a `trusted_hash`. Trust is keyed by position, so changing the order of entries asks again.
- **Events seen:** `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse` and `Stop`. `PermissionRequest` wasn't observed because this Codex is set to `approval_policy = "never"`.
- **Payload keys:** `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `model`, `permission_mode` and `turn_id`. `UserPromptSubmit` adds `prompt`; `Stop` adds `last_assistant_message`.
- **Tool names:** the shell tool is `Bash`. The question tool is **`request_user_input_async`**, with `tool_input.questions[].title` and `.options`. It returns `{"accepted": true}` straight away, and the turn ends with `Stop` while the question card is still waiting. The row stays yellow (`Session.awaitingAnswer`) until the next prompt.
- **Session ids:** the hook's `session_id` is the thread id (for example `01a1b216-4632-7b80-84c3-a26990f6802f`).
- **Deep link:** `codex://threads/<thread id>` opens exactly that thread. Confirmed by hand.
- **Codex Cloud (2026-12-30):** `chatgpt.com/backend-api/wham/tasks/list` answers but is empty; the app now uses `codex-cloud-backend.chatgpt.com/grpc` (JSON in and out, 64-bit numbers as strings). An empty list comes back as `{"data": {}}`. No thread waiting on the user was seen live: the flag names come from the app's own code.

### What follows from this

- Opening a session uses deep links for both apps; no Accessibility walk of the sidebar is needed. For Claude, `local_<uuid>` is looked up from `cliSessionId` on demand and cached (`ClaudeSessionIndex`).
- `HookInstaller.codexEvents` keeps `PermissionRequest`, because Codex supports it and it fires once approvals are turned on. `Notification` stays Claude-only.
- A denied permission and Esc are only visible in the transcript, so Claude transcripts are watched while a row isn't done.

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

## Files the apps write (as used, December 2026)

These are read-only for Agent Glance. Field names are what the parsers in `AgentGlanceCore` look for; anything else in these files is ignored.

### Claude app session records

`~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_<uuid>.json`, one per desktop session (`ClaudeSessionIndex` in `DeepLinks.swift`).

- `cliSessionId`: the hook's `session_id`. `sessionId` (or the file name): the app's `local_<uuid>` id for the deep link.
- `title`: the session's title, including renames.
- `turnOpenAt`: present while a turn runs.
- `isArchived`.
- Waiting on you after a finished turn, mirroring the app's own "needs input" rule: `postTurnSummary.status_category == "blocked"` (with `needs_action` as the text), counted only while `postTurnSummaryFor` equals `lastAssistantUuid`; or `standingAsk` (`at` in milliseconds, `text`), which the app keeps for 7 days.
- The app rewrites a busy session's record many times a second, so it is re-read at most every 0.25 s.

### Claude Code transcripts

The `.jsonl` file named by the hook's `transcript_path` (`TranscriptSignals`, `TranscriptPreview`, `BackgroundTasks`).

- **End of turn:** an `assistant` entry with `message.stop_reason` `end_turn` or `stop_sequence`.
- **Esc or denial:** a `user` entry with `toolUseResult: "User rejected tool use"`, or text starting `[Request interrupted by user`.
- **Error stop:** an `assistant` entry with `isApiErrorMessage: true`. With `error: "rate_limit"`, or text like "You've hit your 5-hour limit · resets 12:10pm", it is a usage limit; otherwise an error.
- **Background work:** a `user` entry whose `toolUseResult` has `backgroundTaskId` (a background command) or `status: "async_launched"` with `agentId` (an async subagent). It is finished once a `<task-notification>` containing `<task-id>…</task-id>` for that id appears, at any depth in a later entry. A Workflow run's launch has `taskId`, `taskType: "local_workflow"` and `runId`. Its agents are logged in `<transcript minus .jsonl>/subagents/workflows/<runId>/journal.jsonl`: `{"type":"started","agentId":…}` per agent, then a `result` (or error) line with the same `agentId`. `<transcript minus .jsonl>/workflows/<runId>.json` is written when the run ends, with `status` (`completed`, `killed`, …); a stopped run may never get a notice.
- **Process to session:** a Claude Code process carries `--session-id=<id>` or `--resume=<id>` in its arguments (a fork has `--resume=<parent> --fork-session --session-id=<own>`). Processes the Claude app starts also have `CLAUDE_CODE_HOST_SESSION_ID` (the app's `local_…` id) and `CLAUDE_CODE_OAUTH_TOKEN` in their environment. macOS exposes both through `KERN_PROCARGS2` for the user's own processes.

### Codex files

- `~/.codex/session_index.jsonl`: one JSON object per line with `id` (the thread id) and `thread_name`. The last line for an id wins.
- `~/.codex/sessions/YYYY/MM/DD/*.jsonl` (rollouts): `event_msg` entries whose `payload.type` is `task_complete` (with an `error.message` when the turn failed, for example a used-up limit), `turn_aborted`, `task_started` or `user_message`. After a turn Codex also writes `rate_limits` with `primary` and `secondary` windows (`used_percent`, `window_minutes`, `resets_at` in seconds); Agent Glance shows the last of these when the live usage request fails.
- **Codex progress and questions in rollouts** (seen 2026-12-30, CLI core 0.180.0-alpha.5.1 inside ChatGPT.app 26.1218, which keeps the bundle id `com.openai.codex`): each finished step is an `event_msg` with `payload.type: "item_completed"` and an `item` whose `type` is `CommandExecution` (`parsed_cmd[]`), `FileChange` (`changes` keyed by path), `McpToolCall` (`appName`, `server`), `Extension` (`kind`, e.g. `web.search`), `ImageView`, `ContextCompaction`, `Reasoning`, `AgentMessage` or `UserMessage`. A question is a `response_item` `function_call` named `request_user_input_async`, followed by an `AgentMessage` item whose `id` is that call's `call_id` and whose text is the question with its choices. The answer is a `UserMessage` item, often in the same turn.
- `~/.codex/auth.json`: `tokens.access_token` and `tokens.account_id` of a ChatGPT login.

## Logins and endpoints (as used, December 2026)

None of these are public APIs. They were found by watching what Claude Code, the Claude app and Codex do, and are used read-only with the user's own login.

- **Claude CLI login:** the keychain generic password with service `Claude Code-credentials`. Its value is JSON: `claudeAiOauth.accessToken` and `claudeAiOauth.expiresAt` (milliseconds). The CLI keeps it fresh only while it is used.
- **Claude organization:** `~/.claude.json`, `oauthAccount.organizationUuid`.
- **Claude usage:** `GET https://api.anthropic.com/api/oauth/usage` with `Authorization: Bearer <token>` and `anthropic-beta: oauth-2025-04-20`. Newer answers have `limits[]` with `percent_precise` or `percent`, `resets_at`, `kind` (`session`, `weekly_all`), `group` and an optional `scope.model.display_name`. Older answers have `five_hour`, `seven_day`, `seven_day_opus` and `seven_day_sonnet`, each with `utilization` and `resets_at`. The endpoint is rate limited per account, and Claude Code reads it too, so it is asked at most once a minute.
- **Codex usage:** `GET https://chatgpt.com/backend-api/wham/usage` with `Authorization: Bearer <token>` and `ChatGPT-Account-Id`. The answer has `rate_limit.primary_window` and `secondary_window`, each with `used_percent`, `limit_window_seconds` and `reset_at` (seconds).
- **Cloud sessions:** `GET https://api.anthropic.com/v1/code/sessions?limit=100` with the Claude bearer token, `anthropic-version: 2023-06-01` and `x-organization-uuid`. Each item of `data[]` has `id` (`cse_…`), `title`, `status` (`archived` once closed), `status_bucket` (`working`, `blocked`, …), `worker_status` (`running`, `requires_action`, …), `status_line`, and `last_event_at` / `updated_at` / `created_at`. Remote Control sessions (`environment_kind: "bridge"`, or a `bound_device_uuid`) run on a Mac and are skipped. Deep link: `claude://claude.ai/epitaxy/<cse_id>`; on the web, `https://claude.ai/code/<id>`.
- **Cloud session agents:** `GET https://api.anthropic.com/v1/code/sessions/<id>/events?limit=100&sort_order=desc` (same headers), with an `exclude_types=` for every message type but `system`. `data[]` items are `{created_at, payload}`; `payload` is the session's own message. `task_progress` with `workflow_progress` is a full snapshot of a Workflow run (`task_id`): `workflow_agent` entries with `state` `start`/`progress` while running, `done` after. `task_started` has `task_type` (`local_workflow`, `local_agent` + `is_backgrounded`, `local_bash`); `task_notification`, or `task_updated` with `patch.status`, ends a task. Read every 5 s per working session.
