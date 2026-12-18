#!/data/data/com.termux/files/usr/bin/sh
# opencode2 - wrapper for the OpenCode CLI built for Android/Termux (bionic) by opencode-termux.
# (Termux's fixed prefix: Node and other callers exec it directly, without termux-exec.)
#
# Adapted from guysoft/opencode-termux scripts/make-packages-v2.sh (MIT License, Copyright (c) 2025 Guy Sheffer);
# the same lookup, so a zip from either project unpacks and runs the same way:
#   flat zip:  opencode2, opencode2.bin, [libopentui.so] in one directory
#   package:   bin/opencode2 and libexec/opencode2/{opencode2.bin,libopentui.so}
# Programs that embed OpenCode may run opencode2.bin directly and set the same variables themselves.
set -eu

SELF="$(readlink -f "$0" 2>/dev/null || echo "$0")"
DIR="$(CDPATH='' cd -- "$(dirname "$SELF")" && pwd)"
# Termux sets PREFIX; without it the installed-package candidate is simply the one next to this script
LIBEXEC_PREFIX="${PREFIX:-$DIR/..}/libexec/opencode2"

# The library dir: the installed layout first, then the flat zip, so an upgrade never picks up a stale flat copy.
NATIVE_LIB_DIR=""
for candidate in "$DIR/../libexec/opencode2" "$LIBEXEC_PREFIX" "$DIR"; do
    if [ -f "$candidate/opencode2.bin" ]; then
        NATIVE_LIB_DIR="$candidate"
        break
    fi
done
if [ -n "$NATIVE_LIB_DIR" ]; then
    # OpenTUI's renderer (the TUI only; `acp` and `serve` do not load it) is read from the real filesystem.
    if [ -f "$NATIVE_LIB_DIR/libopentui.so" ]; then
        export OPENTUI_LIB_PATH="$NATIVE_LIB_DIR/libopentui.so"
    fi
    export LD_LIBRARY_PATH="$NATIVE_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

# @parcel/watcher has no Android build (this build replaces its binding with a stub); say so up front.
# OpenCode 2.6 reads OPENCODE_DISABLE_FILEWATCHER; 2.0 read the EXPERIMENTAL name.
export OPENCODE_DISABLE_FILEWATCHER="${OPENCODE_DISABLE_FILEWATCHER:-true}"
export OPENCODE_EXPERIMENTAL_DISABLE_FILEWATCHER="${OPENCODE_EXPERIMENTAL_DISABLE_FILEWATCHER:-true}"

for candidate in \
    "$DIR/../libexec/opencode2/opencode2.bin" \
    "$LIBEXEC_PREFIX/opencode2.bin" \
    "$DIR/opencode2.bin"
do
    if [ -x "$candidate" ]; then
        exec "$candidate" "$@"
    fi
done

echo "opencode2: error: could not find opencode2.bin" >&2
exit 127
