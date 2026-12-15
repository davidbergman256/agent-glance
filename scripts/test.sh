#!/bin/sh
# Runs the test suite. Use this rather than bare `swift test`: under Command Line Tools the
# Swift Testing framework lives outside the default search paths, so its -F/-rpath flags are
# added here. Xcode finds it on its own, so with Xcode selected (as on CI) they are left out.
# Extra arguments go to `swift test` (for example `--filter HookInstaller`).
set -e
cd "$(dirname "$0")/.."
. scripts/toolchain.sh

# Some tests run the real hook binary, so build it first.
swift build --product agent-glance-hook -q

if uses_command_line_tools; then
    F="$CLT_DIR/Library/Developer/Frameworks"
    L="$CLT_DIR/Library/Developer/usr/lib"
    exec swift test -Xswiftc -F -Xswiftc "$F" -Xlinker -F -Xlinker "$F" \
        -Xlinker -rpath -Xlinker "$F" -Xlinker -rpath -Xlinker "$L" "$@"
fi
exec swift test "$@"
