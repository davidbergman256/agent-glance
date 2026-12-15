# Security

Report privately: **Security** tab → **Report a vulnerability**. Include the version (menu → About), your macOS version and how to reproduce it. Only the latest release is fixed.

In scope:

- the event socket (`~/Library/Application Support/AgentGlance/events.sock`, folder 0700)
- the hook entries and the helper they run (injection, replacement, damage to the user's own hooks)
- login handling: read without consent, written anywhere, or sent to a host other than its issuer
- dictated text landing outside the verified session, or clipboard leaks
- private data in Copy Debug Info
- the update check being redirected

Out of scope: bugs in Claude Code, the Claude app, Codex or macOS, and attacks that already require control of the user account.
