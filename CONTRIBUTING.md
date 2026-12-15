# Contributing

Open an issue before anything large. No new dependencies.

## Build and test

macOS 26+, Swift 6.2, Command Line Tools or Xcode 26 (the scripts pick whichever is active).

```sh
scripts/test.sh [--filter Suite]   # use this, not bare `swift test` (adds CLT Swift Testing paths)
scripts/bundle.sh [--install]      # build/sign "build/Agent Glance.app" [copy to ~/Applications]
UNIVERSAL=1 scripts/bundle.sh      # arm64 + x86_64
```

Signing identity order: `$SIGN_IDENTITY`, Developer ID, a cert named "Agent Glance Dev", then ad hoc. Ad hoc changes every build, so macOS drops the Accessibility/Microphone grants; a self-signed "Agent Glance Dev" code-signing cert avoids that.

CI runs tests and a universal bundle on pushes to `main` and on PRs. Keep the build warning-free (not enforced by CI).

## Rules

- Logic goes in `AgentGlanceCore` as pure, tested code; the app target only wires AppKit, Accessibility and the network. Tests never touch the real `~/.claude`, `~/.codex` or support folder.
- Doc comments explain *why*.
- The hook helper prints nothing, always exits 0 and is fast. The installer never reorders or rewrites the user's own hooks.
- Nothing credentialed or networked runs without consent. Logins are never written, logged or sent anywhere but their issuer. Copy Debug Info never includes tokens, titles, folders or prompts.
- Never change the bundle id `com.agentglance.app`.
- If you rely on, or find a change in, undocumented Claude/Codex behavior, update [docs/reverse-engineering-notes.md](docs/reverse-engineering-notes.md) in the same PR.
- Conventional commits. Add user-visible changes under `Unreleased` in [CHANGELOG.md](CHANGELOG.md).

## Releasing

1. Move `Unreleased` in CHANGELOG under the version. Set `CFBundleShortVersionString` in `Resources/Info.plist` (builds without tags fall back to it).
2. `git tag vX.Y.Z && git push origin vX.Y.Z`. The release workflow builds, signs, optionally notarizes, and leaves a draft release with the zip and `.sha256`. Review it and publish.

| Secret | |
| --- | --- |
| `MACOS_CERT_P12_BASE64`, `MACOS_CERT_PASSWORD` | Required. A Developer ID Application cert (.p12, base64) and its password. Use the same identity for every release, or users lose their permission grants. |
| `NOTARY_KEY_P8_BASE64`, `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` | Optional (all or none). App Store Connect API key for notarization. |

Locally: `scripts/release.sh X.Y.Z [--publish]` writes `dist/`. It notarizes when `NOTARY_PROFILE` (or `NOTARY_KEY`/`NOTARY_KEY_ID`/`NOTARY_ISSUER`) is set with a Developer ID, refuses ad hoc, and only publishes a draft with `--publish`.

The icon is generated: `swift scripts/make-icon.swift`.
