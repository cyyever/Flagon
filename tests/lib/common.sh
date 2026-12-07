#!/bin/bash
#
# Shared helpers for Flagon test/diagnostic shell scripts.
# All build scripts have moved to cmake/scripts/*.cmake; this file keeps only
# the runtime/toolchain discovery helpers consumed by tests/.

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Default to the runtime actually shipped with the installed application.
# Development runs may explicitly override the app, Contents root or binaries.
FLAGON_APP_PATH="${FLAGON_APP_PATH:-/Applications/Flagon.app}"
FLAGON_RUNTIME_CONTENTS="${FLAGON_RUNTIME_CONTENTS:-$FLAGON_APP_PATH/Contents/Helpers/Game.app/Contents}"
FLAGON_WINE="${FLAGON_WINE:-$FLAGON_RUNTIME_CONTENTS/MacOS/wine}"
FLAGON_WINESERVER="${FLAGON_WINESERVER:-$FLAGON_RUNTIME_CONTENTS/Helpers/wineserver}"
FLAGON_WINE_PE="$FLAGON_RUNTIME_CONTENTS/Resources/Wine"
FLAGON_WINE_NATIVE="$FLAGON_RUNTIME_CONTENTS/Frameworks"

FLAGON_MACOS_DEPLOYMENT_TARGET="27.0"
export MACOSX_DEPLOYMENT_TARGET="$FLAGON_MACOS_DEPLOYMENT_TARGET"

if [ -z "${DEVELOPER_DIR:-}" ]; then
    if [ -d /Library/Developer/CommandLineTools ]; then
        DEVELOPER_DIR=/Library/Developer/CommandLineTools
    else
        DEVELOPER_DIR="$(xcode-select -p 2>/dev/null)"
    fi
fi
export DEVELOPER_DIR

# bottle_shellenv <bottle-dir> — emit shell `export` lines (for `eval`) matching
# Flagon/Core/Wine/Wine.swift (constructWineEnvironment).
bottle_shellenv() {
    local bottle_dir="$1"
    if [ -z "$bottle_dir" ] || [ ! -d "$bottle_dir" ]; then
        echo "bottle_shellenv: bottle directory not found: '$bottle_dir'" >&2
        return 1
    fi
    printf 'export PATH=%q\n' "$(dirname "$FLAGON_WINE"):$(dirname "$FLAGON_WINESERVER"):$PATH"
    printf 'export WINEPREFIX=%q\n' "$bottle_dir"
    printf 'export WINEMSYNC=${WINEMSYNC:-1}\n'
}

require_tools() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || {
            echo "ERROR: $t not found" >&2
            exit 1
        }
    done
}

flagon_llvm_mingw_dir() {
    local prefix="$PROJECT_DIR/vendor/llvm23"
    if [ ! -f "$prefix/.mingw-built" ] || [ ! -x "$prefix/bin/x86_64-w64-mingw32-clang" ] || [ ! -x "$prefix/bin/i686-w64-mingw32-clang" ]; then
        echo "ERROR: pure LLVM 23 Windows PE toolchain not built at $prefix." >&2
        echo "       Run 'cmake --build build/cmake --target llvm-mingw' first." >&2
        return 1
    fi
    printf '%s\n' "$prefix/bin"
}
