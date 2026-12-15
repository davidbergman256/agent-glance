# Security policy

## Reporting a vulnerability

Please report security problems privately through GitHub: open the repository's **Security** tab and choose **Report a vulnerability**. Don't open a public issue for them.

Include what you found, how to reproduce it, the Agent Glance version (menu → About Agent Glance) and your macOS version. The maintainer aims to reply within a week. Once a fix is released, the advisory is published with credit to you unless you'd rather not be named.

Only the latest release gets security fixes.

## Scope

Agent Glance runs with your user's rights and handles a few sensitive things. Reports about any of these are especially welcome:

- **The local event socket** (`~/Library/Application Support/AgentGlance/events.sock`). Its folder is private to your user (0700). Ways for another user or a sandboxed process to send fake events, or to read what the hooks send, are in scope.
- **The hooks** in `~/.claude/settings.json` and `~/.codex/hooks.json`, and the helper they run (`~/Library/Application Support/AgentGlance/bin/agent-glance-hook`). For example: command injection through the helper path, the installer damaging or rewriting the user's other hooks, or the helper being replaced by something else.
- **Login handling.** Agent Glance borrows the Claude and Codex logins already on the Mac (the keychain item `Claude Code-credentials`, Claude Code processes' environment, `~/.codex/auth.json`), read-only and only with the user's consent. A login reaching any host other than the one that issued it, being written to disk or logs, or being read without consent is in scope.
- **Typing into other apps.** Dictated text is pasted only into a session verified to be in front. Ways to make it land somewhere else, or to leak or keep clipboard contents, are in scope.
- **Copy Debug Info** including anything private (tokens, session titles, folders, prompts).
- **The update check** being redirected to a different download.

Out of scope: problems in Claude Code, the Claude app, Codex or macOS themselves (report those to Anthropic, OpenAI or Apple), and attacks that already need full control of your user account.
