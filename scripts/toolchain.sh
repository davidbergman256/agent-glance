# Sourced by the build scripts (not run on its own): settles which developer directory builds.
#
# Command Line Tools are enough to build, test and sign this app, and the scripts used to pin
# them. That broke on machines (and CI runners) where Xcode is the toolchain. So the pin now
# applies only when nothing else was chosen: DEVELOPER_DIR is unset and xcode-select points
# at the Command Line Tools, or at an Xcode that is no longer there. A selected, present Xcode
# is left alone.

CLT_DIR=/Library/Developer/CommandLineTools

if [ -z "${DEVELOPER_DIR:-}" ]; then
    selected_dir="$(xcode-select -p 2>/dev/null || true)"
    case "$selected_dir" in
        "$CLT_DIR"*) DEVELOPER_DIR="$CLT_DIR" ;;
        *) if [ -z "$selected_dir" ] || [ ! -d "$selected_dir" ]; then
               [ -d "$CLT_DIR" ] && DEVELOPER_DIR="$CLT_DIR"
           fi ;;
    esac
    if [ -n "${DEVELOPER_DIR:-}" ]; then export DEVELOPER_DIR; fi
    unset selected_dir
fi

# The developer directory the tools will actually use.
ACTIVE_DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"

# True when building with the Command Line Tools rather than Xcode. They ship Swift Testing
# outside the compiler's default search paths, so test.sh has to point at it.
uses_command_line_tools() {
    case "$ACTIVE_DEVELOPER_DIR" in
        "$CLT_DIR"*) return 0 ;;
        *) return 1 ;;
    esac
}
