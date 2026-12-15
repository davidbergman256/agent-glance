#!/bin/sh
# Builds and signs "build/Agent Glance.app" from the SwiftPM products.
#
#   scripts/bundle.sh [--release] [--install]
#
#   --release   refuse to sign ad hoc (a release must carry a real identity)
#   --install   copy the app to ~/Applications afterwards (quits a running copy first)
#
# Environment:
#   VERSION=1.2.3       version to stamp; default: latest git tag (without "v"), else Info.plist
#   BUILD=42            build number; default: number of commits on HEAD, else 1
#   SIGN_IDENTITY=...   codesign identity (name or SHA-1); "-" means ad hoc
#   UNIVERSAL=1         build arm64 + x86_64 and join them with lipo
#
# Works with Command Line Tools alone; Xcode is used when it is the selected toolchain.
set -eu
cd "$(dirname "$0")/.."
. scripts/toolchain.sh

RELEASE=0
INSTALL=0
for arg in "$@"; do
    case "$arg" in
        --release) RELEASE=1 ;;
        --install) INSTALL=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        *) echo "bundle.sh: unknown option $arg" >&2; exit 2 ;;
    esac
done

APP="build/Agent Glance.app"
PLIST="$APP/Contents/Info.plist"
PRODUCTS="AgentGlance agent-glance-hook"

# MARK: Signing identity
#
# Chosen first, so a --release build without one fails before spending minutes compiling.
# Order: what the caller asked for; a Developer ID (the only kind Gatekeeper accepts from
# strangers); the author's local self-signed "Agent Glance Dev" (a stable identity keeps the
# Accessibility and Microphone grants across rebuilds, which ad hoc signing loses every time);
# ad hoc. The self-signed certificate isn't trusted, so it only shows up without -v.
#
# An identity found here is passed to codesign by its SHA-1, not its name: after a certificate
# is renewed the old one stays valid too, and codesign refuses a name that matches both.
#
# A Developer ID signature is what notarization checks, and it needs a secure timestamp from
# Apple's server. Other identities skip the timestamp so offline builds work.
IS_DEVELOPER_ID=0
if [ -n "${SIGN_IDENTITY:-}" ]; then
    IDENTITY="$SIGN_IDENTITY"
    IDENTITY_NAME="$IDENTITY"
    case "$IDENTITY" in
        "Developer ID Application:"*) IS_DEVELOPER_ID=1 ;;
        -) ;;
        *) if security find-identity -p codesigning 2>/dev/null | grep -F "$IDENTITY" | grep -q '"Developer ID Application:'; then
               IS_DEVELOPER_ID=1
           fi ;;
    esac
else
    DEVID="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/^ *[0-9][0-9]*) \([0-9A-F]\{40\}\) "\(Developer ID Application: .*\)"$/\1 \2/p' | head -n 1)"
    if [ -n "$DEVID" ]; then
        IDENTITY="${DEVID%% *}"
        IDENTITY_NAME="${DEVID#* }"
        IS_DEVELOPER_ID=1
    else
        # Listed without -v (the certificate isn't trusted), so its line may end in a status.
        IDENTITY="$(security find-identity -p codesigning 2>/dev/null \
            | sed -n 's/^ *[0-9][0-9]*) \([0-9A-F]\{40\}\) "Agent Glance Dev"\( (.*)\)\{0,1\}$/\1/p' | head -n 1)"
        if [ -n "$IDENTITY" ]; then
            IDENTITY_NAME="Agent Glance Dev"
        else
            IDENTITY="-"
            IDENTITY_NAME="-"
        fi
    fi
fi

if [ "$RELEASE" = 1 ] && [ "$IDENTITY" = "-" ]; then
    cat >&2 <<'MSG'
bundle.sh: --release refuses to sign ad hoc.
An ad hoc signature names no developer: it can't be notarized, Gatekeeper warns about it as
unidentified, and macOS forgets the user's Accessibility and Microphone grants on every update.
Install a "Developer ID Application" certificate in the keychain, or set SIGN_IDENTITY to one.
MSG
    exit 1
fi
if [ "$RELEASE" = 1 ] && [ "$IS_DEVELOPER_ID" = 0 ]; then
    echo "bundle.sh: warning: \"$IDENTITY_NAME\" is not a Developer ID; other Macs will not open this build." >&2
fi

# MARK: Build

if [ "${UNIVERSAL:-0}" = 1 ]; then
    # One build per architecture via --triple, then lipo. (`swift build --arch a --arch b`
    # needs Xcode's build system; this works with Command Line Tools too.) Each build's
    # products are copied out before the next one, because newer SwiftPM build systems put
    # every triple's products in the same directory.
    MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
    BIN="build/universal"
    rm -rf "$BIN"
    for arch in arm64 x86_64; do
        triple="$arch-apple-macosx$MIN_OS"
        swift build -c release --triple "$triple" -q
        arch_bin="$(swift build -c release --triple "$triple" --show-bin-path)"
        mkdir -p "$BIN/$arch"
        for product in $PRODUCTS; do cp "$arch_bin/$product" "$BIN/$arch/"; done
    done
    for product in $PRODUCTS; do
        lipo -create "$BIN/arm64/$product" "$BIN/x86_64/$product" -output "$BIN/$product"
    done
else
    swift build -c release -q
    BIN="$(swift build -c release --show-bin-path)"
fi

# MARK: Assemble

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$PLIST"
for product in $PRODUCTS; do cp "$BIN/$product" "$APP/Contents/MacOS/"; done
cp Resources/AppIcon.icns LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"

# MARK: Version stamp
#
# Stamped into the copy, never into Resources/Info.plist, so builds don't dirty the tree.
if [ -z "${VERSION:-}" ]; then
    VERSION="$(git describe --tags --abbrev=0 2>/dev/null || true)"
fi
if [ -z "$VERSION" ]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
    echo "bundle.sh: warning: no git tag found (a source zip or shallow clone?); stamping $VERSION from Resources/Info.plist. Set VERSION=x.y.z to override." >&2
fi
VERSION="${VERSION#v}"
if [ -z "${BUILD:-}" ]; then
    BUILD="$(git rev-list --count HEAD 2>/dev/null || true)"
fi
BUILD="${BUILD:-1}"
COMMIT="$(git rev-parse --short=12 HEAD 2>/dev/null || true)"
if [ -n "$COMMIT" ] && ! git diff --quiet HEAD -- 2>/dev/null; then
    COMMIT="$COMMIT-dirty"
fi
/usr/libexec/PlistBuddy \
    -c "Set :CFBundleShortVersionString $VERSION" \
    -c "Set :CFBundleVersion $BUILD" \
    -c "Set :AGGitCommit $COMMIT" \
    "$PLIST"

# MARK: Sign
#
# Inside out and without --deep: the hook is signed on its own first (it is also copied out
# of the bundle and run from Application Support, so it needs a signature and identifier of
# its own), then the app, which seals the hook in. Hardened runtime always, as notarization
# requires; the app's only entitlement is the microphone, which hardened runtime otherwise
# blocks. Extended attributes are cleared because codesign rejects some of them.
if [ "$IS_DEVELOPER_ID" = 1 ]; then TIMESTAMP="--timestamp"; else TIMESTAMP="--timestamp=none"; fi
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign "$IDENTITY" --options runtime "$TIMESTAMP" \
    --identifier com.agentglance.hook "$APP/Contents/MacOS/agent-glance-hook"
codesign --force --sign "$IDENTITY" --options runtime "$TIMESTAMP" \
    --entitlements Resources/AgentGlance.entitlements "$APP"
codesign --verify --strict --deep "$APP"

if [ "$IDENTITY" = "-" ]; then
    echo "signed ad hoc (macOS forgets Accessibility and Microphone grants on every rebuild)"
else
    if [ "$IDENTITY_NAME" = "$IDENTITY" ]; then
        echo "signed with: $IDENTITY"
    else
        echo "signed with: $IDENTITY_NAME ($IDENTITY)"
    fi
fi
echo "built $APP ($VERSION, build $BUILD$( [ "${UNIVERSAL:-0}" = 1 ] && echo ', universal' ))"

if [ "$INSTALL" = 1 ]; then
    mkdir -p "$HOME/Applications"
    pkill -x AgentGlance 2>/dev/null || true
    rm -rf "$HOME/Applications/Agent Glance.app"
    cp -R "$APP" "$HOME/Applications/"
    echo "installed $HOME/Applications/Agent Glance.app"
fi
