# Contributing to Agent Glance

Thanks for helping. Bug reports, fixes and small focused features are all welcome. For anything larger, please open an issue first so we can agree on the approach before you spend time on it.

## Toolchain

- macOS 26 or later.
- Either the Command Line Tools (`xcode-select --install`) or Xcode 26. The scripts pick the right one: they use the Command Line Tools when `DEVELOPER_DIR` is unset and `xcode-select` points at them (or at an Xcode that is missing), and otherwise whatever is selected.
- Swift 6.2 with the Swift 6 language mode. There are no third-party dependencies, and new ones won't be accepted.

## Build and test

```sh
scripts/test.sh                          # all tests; extra arguments go to `swift test`
scripts/test.sh --filter HookInstaller   # one suite
scripts/bundle.sh                        # build and sign "build/Agent Glance.app"
scripts/bundle.sh --install              # ...and copy it to ~/Applications (quits a running copy)
UNIVERSAL=1 scripts/bundle.sh            # arm64 + x86_64
```

Use `scripts/test.sh` rather than bare `swift test`: with the Command Line Tools, Swift Testing lives outside the default search paths and the script adds them. It also builds the hook binary first, since some tests run it.

The build must stay free of warnings. CI runs the tests and a universal bundle on pushes to `main` and on every pull request.

**Signing for local builds.** `bundle.sh` signs with `$SIGN_IDENTITY`, else the first "Developer ID Application" identity, else a certificate named "Agent Glance Dev", else ad hoc. macOS ties the Accessibility and Microphone grants to the signature, and an ad hoc signature changes on every build, so you'd have to grant them again after each rebuild. A self-signed code-signing certificate named "Agent Glance Dev" (Keychain Access → Certificate Assistant → Create a Certificate) avoids that.

**Testing without touching your real setup.** A bundled build installs hooks into your real `~/.claude/settings.json` and `~/.codex/hooks.json`, like any release. Unit tests never do: they use temporary directories. Keep it that way; a test must never read or write the real `~/.claude`, `~/.codex` or `~/Library/Application Support/AgentGlance`.

## Code layout and style

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the parts fit together.

- **`AgentGlanceCore` holds the logic and has the tests.** Anything that decides something (a state change, parsing, a retry delay, which way to open a session, whether to paste or copy) belongs in Core as a pure function or small type, with tests. The app target wires it to AppKit, Accessibility and the network and should stay thin.
- **Small, focused types.** One job per type, named for that job.
- **Doc comments explain why.** Say what problem a piece of code solves and why it is done this way, especially for anything surprising (a timing, a workaround, an undocumented behaviour). Don't restate what the code says.
- **Plain user-facing English.** Notices and menu items are short, concrete sentences that say what happened and, if something failed, what to do. Never claim more than happened ("Opened Terminal; Agent Glance can't pick the tab", not "Opened the session").
- **The agent must never notice us.** The hook helper prints nothing, always exits 0 and gives up fast. Hook installation never rewrites or reorders the user's own hooks.
- **Privacy by default.** Nothing credentialed or networked runs without the user's consent. Logins are read-only, never written, logged or persisted, and only sent to the service that issued them. Copy Debug Info must never include tokens, titles, folders or prompts.
- Don't change the bundle id (`com.agentglance.app`): it would reset everyone's permission grants and preferences.

## Undocumented interfaces

Agent Glance depends on how Claude Code, the Claude app and Codex behave: hook payloads, files they write, deep links, Accessibility labels and usage endpoints. None of it is a stable API.

If your change depends on one of these, or you find that one has changed, update [docs/reverse-engineering-notes.md](docs/reverse-engineering-notes.md) in the same pull request. Say what you observed, how, the date and the app versions. Add a fixture or test that pins the shape you rely on where you can.

## Pull requests

- One topic per pull request, with tests for the logic you add or change.
- Conventional commit messages (`feat:`, `fix:`, `docs:`, `refactor:`, `build:`…).
- Add a line to the `Unreleased` section of [CHANGELOG.md](CHANGELOG.md) for anything a user would notice.
- Update the README when behaviour, permissions, files or network use change.

## Making a release

Maintainers only.

1. Move the `Unreleased` entries in CHANGELOG.md under the new version and date.
2. Set `CFBundleShortVersionString` in `Resources/Info.plist` to the new version and commit. Release builds take their version from the tag, but a build without tags (the "Source code" zip, a shallow clone) falls back to the plist value, and a stale one there makes the app report an update forever.
3. Tag and push: `git tag v1.2.3 && git push origin v1.2.3`.
4. The release workflow (`.github/workflows/release.yml`) imports the signing certificate, runs `scripts/release.sh 1.2.3 --publish` and leaves a **draft** release with `AgentGlance-1.2.3.zip` and its `.sha256`. Check it, edit the notes, and publish it.

The workflow needs these repository secrets:

| Secret | |
| --- | --- |
| `MACOS_CERT_P12_BASE64` | Required. A "Developer ID Application" certificate with its private key, as a base64-encoded .p12 |
| `MACOS_CERT_PASSWORD` | Required. The .p12's password |
| `NOTARY_KEY_P8_BASE64`, `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` | Optional, all three or none. An App Store Connect API key for notarization. Without them the release is signed but not notarized, and users have to use "Open Anyway" (see the README). |

To release from your own Mac instead: `scripts/release.sh 1.2.3` builds, tests, zips and (with a Developer ID identity and notary credentials in `NOTARY_PROFILE`, or `NOTARY_KEY` + `NOTARY_KEY_ID` + `NOTARY_ISSUER`) notarizes and staples, all into `dist/`. Nothing leaves your Mac unless you add `--publish`, which needs `gh` and creates a draft release. Release builds refuse to sign ad hoc.

Sign every release with the same identity. macOS keeps users' Accessibility and Microphone grants across updates only when the signature's identity stays the same.

The app icon is generated: `swift scripts/make-icon.swift` rewrites `Resources/AppIcon.icns`.
