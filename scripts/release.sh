#!/bin/sh
# Makes a release: runs the tests, builds the universal app signed for release, zips it for
# GitHub Releases with its SHA-256 next to it, and notarizes and staples it when notary
# credentials are set and the signature is a Developer ID.
#
#   scripts/release.sh VERSION [--publish]
#
#   VERSION     1.2.3 or v1.2.3 (a suffix such as 1.2.3-beta.1 makes a prerelease)
#   --publish   also put the zip and checksum on a draft GitHub release v<VERSION> (needs gh);
#               without it nothing leaves this Mac
#
# Notarization credentials (optional), either:
#   NOTARY_PROFILE=name     a keychain profile from `xcrun notarytool store-credentials`
#   NOTARY_KEYCHAIN=path    (with NOTARY_PROFILE) the keychain holding it, if not the default
# or an App Store Connect API key:
#   NOTARY_KEY=path/AuthKey_XXXX.p8  NOTARY_KEY_ID=XXXX  NOTARY_ISSUER=uuid
#
# SIGN_IDENTITY and BUILD pass through to bundle.sh. Output goes to dist/.
set -eu
cd "$(dirname "$0")/.."
. scripts/toolchain.sh

VERSION=""
PUBLISH=0
for arg in "$@"; do
    case "$arg" in
        --publish) PUBLISH=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        -*) echo "release.sh: unknown option $arg" >&2; exit 2 ;;
        *) [ -z "$VERSION" ] || { echo "release.sh: more than one version given" >&2; exit 2; }
           VERSION="${arg#v}" ;;
    esac
done
if ! printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
    echo "usage: scripts/release.sh VERSION [--publish]   (VERSION like 1.2.3 or 1.2.3-beta.1)" >&2
    exit 2
fi

APP="build/Agent Glance.app"
NAME="AgentGlance-$VERSION.zip"
ZIP="dist/$NAME"
TAG="v$VERSION"

# Checked before the long build, so a doomed publish fails in seconds.
if [ "$PUBLISH" = 1 ]; then
    command -v gh >/dev/null || { echo "release.sh: --publish needs the GitHub CLI (gh)" >&2; exit 1; }
    gh auth status >/dev/null 2>&1 || { echo "release.sh: gh is not signed in (gh auth login)" >&2; exit 1; }
    if [ -n "$(git status --porcelain)" ]; then
        echo "release.sh: the working tree has uncommitted changes; commit them before publishing" >&2
        exit 1
    fi
    # A tag that already exists must be the commit being built, or the release would carry a
    # binary from another commit than its tag.
    GIT_TERMINAL_PROMPT=0 git fetch --tags --quiet 2>/dev/null || true
    if TAGGED="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}")"; then
        if [ "$TAGGED" != "$(git rev-parse HEAD)" ]; then
            echo "release.sh: tag $TAG is $TAGGED, not HEAD ($(git rev-parse HEAD)); check out $TAG first" >&2
            exit 1
        fi
    fi
fi

NOTARIZE=0
if [ -n "${NOTARY_PROFILE:-}" ] || [ -n "${NOTARY_KEY:-}" ]; then NOTARIZE=1; fi

scripts/test.sh
VERSION="$VERSION" UNIVERSAL=1 scripts/bundle.sh --release

zip_app() {
    rm -f "$ZIP"
    # ditto keeps the bundle's symlinks, permissions and signature intact; zip(1) can break them.
    ditto -c -k --keepParent "$APP" "$ZIP"
}
mkdir -p dist
zip_app

if codesign -dvv "$APP" 2>&1 | grep -q '^Authority=Developer ID Application:'; then
    DEVELOPER_ID=1
else
    DEVELOPER_ID=0
fi

if [ "$NOTARIZE" = 1 ] && [ "$DEVELOPER_ID" = 0 ]; then
    echo "release.sh: notary credentials are set, but the app isn't signed with a Developer ID; not notarizing" >&2
elif [ "$NOTARIZE" = 1 ]; then
    if [ -n "${NOTARY_PROFILE:-}" ]; then
        set -- --keychain-profile "$NOTARY_PROFILE"
        if [ -n "${NOTARY_KEYCHAIN:-}" ]; then set -- "$@" --keychain "$NOTARY_KEYCHAIN"; fi
    else
        : "${NOTARY_KEY_ID:?NOTARY_KEY needs NOTARY_KEY_ID}" "${NOTARY_ISSUER:?NOTARY_KEY needs NOTARY_ISSUER}"
        set -- --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER"
    fi
    echo "notarizing $ZIP (this takes a few minutes)"
    RESULT="dist/notary-result.json"
    xcrun notarytool submit "$ZIP" "$@" --wait --output-format json > "$RESULT" || true
    STATUS="$(plutil -extract status raw -o - "$RESULT" 2>/dev/null || echo unknown)"
    if [ "$STATUS" != "Accepted" ]; then
        echo "release.sh: notarization finished with status: $STATUS" >&2
        cat "$RESULT" >&2
        SUBMISSION="$(plutil -extract id raw -o - "$RESULT" 2>/dev/null || true)"
        if [ -n "$SUBMISSION" ]; then xcrun notarytool log "$SUBMISSION" "$@" >&2 || true; fi
        exit 1
    fi
    rm -f "$RESULT"
    # Staple the ticket into the app so Gatekeeper can check it offline, then zip that copy.
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute -vv "$APP"
    zip_app
else
    echo "not notarized (set NOTARY_PROFILE, or NOTARY_KEY with NOTARY_KEY_ID and NOTARY_ISSUER)"
fi

(cd dist && shasum -a 256 "$NAME" > "$NAME.sha256")
echo "wrote $ZIP"
echo "wrote $ZIP.sha256: $(cut -d ' ' -f 1 "$ZIP.sha256")"

if [ "$PUBLISH" = 1 ]; then
    if IS_DRAFT="$(gh release view "$TAG" --json isDraft --jq .isDraft 2>/dev/null)"; then
        # A rerun (say, of the release workflow) replaces the draft's assets rather than
        # failing; a release that is already out is never touched.
        if [ "$IS_DRAFT" != true ]; then
            echo "release.sh: release $TAG is already published; not replacing its assets" >&2
            exit 1
        fi
        # A draft made here has no tag until it is published: check the commit it targets.
        TARGET="$(gh release view "$TAG" --json targetCommitish --jq .targetCommitish 2>/dev/null || true)"
        if printf '%s\n' "$TARGET" | grep -Eq '^[0-9a-f]{40}$' && [ "$TARGET" != "$(git rev-parse HEAD)" ]; then
            echo "release.sh: draft release $TAG targets $TARGET, not HEAD; not replacing its assets" >&2
            exit 1
        fi
        gh release upload "$TAG" "$ZIP" "$ZIP.sha256" --clobber
        echo "updated the assets of release $TAG"
    else
        case "$VERSION" in *-*) set -- --prerelease ;; *) set -- ;; esac
        gh release create "$TAG" "$ZIP" "$ZIP.sha256" --draft --generate-notes \
            --title "Agent Glance $VERSION" --target "$(git rev-parse HEAD)" "$@"
        echo "created draft release $TAG; review its notes and publish it on GitHub"
    fi
fi
