#!/bin/bash
#
# Shared helpers for Flagon test/diagnostic shell scripts.
# All build scripts have moved to cmake/scripts/*.cmake; this file keeps only
# the runtime/toolchain discovery helpers consumed by tests/.

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL_DIR="$HOME/Library/Application Support/dev.cyyever.Flagon/Libraries"
X86_DEPS="$PROJECT_DIR/vendor/x86-deps"

WHISKY_X86_64_ARCH_FLAGS="-march=x86-64-v3 -mprefer-vector-width=128"
WHISKY_I386_ARCH_FLAGS="-march=haswell -mprefer-vector-width=128 -mfpmath=sse"
WHISKY_MACOS_DEPLOYMENT_TARGET="27.0"
export MACOSX_DEPLOYMENT_TARGET="$WHISKY_MACOS_DEPLOYMENT_TARGET"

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
    local wine_dir="$INSTALL_DIR/Wine"
    printf 'export PATH=%q\n' "$wine_dir/bin:$PATH"
    printf 'export WINEPREFIX=%q\n' "$bottle_dir"
    printf 'export DYLD_FALLBACK_LIBRARY_PATH=%q\n' "$wine_dir/lib"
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

whisky_llvm_mingw_dir() {
    local prefix="$PROJECT_DIR/vendor/llvm23"
    if [ ! -f "$prefix/.mingw-built" ] || [ ! -x "$prefix/bin/x86_64-w64-mingw32-clang" ] || [ ! -x "$prefix/bin/i686-w64-mingw32-clang" ]; then
        echo "ERROR: pure LLVM 23 Windows PE toolchain not built at $prefix." >&2
        echo "       Run 'cmake --build build/cmake --target llvm-mingw' first." >&2
        return 1
    fi
    printf '%s\n' "$prefix/bin"
}
