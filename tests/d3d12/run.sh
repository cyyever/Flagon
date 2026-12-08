#!/bin/bash
set -euo pipefail

# Exercise the installed builtins, with no native overrides or app-local DLLs.
# A fresh, disposable prefix avoids touching a user's games or wineserver.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
MULLION_STAGE="$PROJECT_DIR/vendor/mullion-install-x86_64"
export PATH="/opt/homebrew/bin:/usr/bin:/bin"
require_tools timeout cmake
if [ -x "$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang" ]; then
    PE_CC="$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang"
    PE_UBSAN_FLAGS=(-fsanitize=undefined -fsanitize-trap=undefined)
else
    require_tools x86_64-w64-mingw32-gcc
    PE_CC="x86_64-w64-mingw32-gcc"
    PE_UBSAN_FLAGS=(-fsanitize=undefined -fsanitize-undefined-trap-on-error)
fi
WINE="$FLAGON_WINE"
SERVER="${WINESERVER:-$FLAGON_WINESERVER}"
INSTALLED="$FLAGON_WINE_PE/x86_64-windows"
[ -x "$WINE" ] || { echo "ERROR: build and install Flagon with the all-stack target first" >&2; exit 1; }
[ "$#" -eq 0 ] || { echo "Usage: $0 (always uses a disposable prefix)" >&2; exit 2; }

STAGE_COPY=$(mktemp -d "${TMPDIR:-/tmp}/flagon-d3d12-stage.XXXXXX")
cleanup_stage() { rm -rf "$STAGE_COPY"; }
trap cleanup_stage EXIT
cmake "-DSTAGE_DIR=$MULLION_STAGE/x86_64-windows" \
    "-DINSTALLED_DIR=$INSTALLED" "-DCOPY_ROOT=$STAGE_COPY" \
    "-DRUNTIME_MANIFEST=$FLAGON_RUNTIME_CONTENTS/Resources/RuntimeManifest.plist" \
    "-DPE_STRIP_EXECUTABLE=$PROJECT_DIR/vendor/llvm23/bin/llvm-strip" \
    -P "$SCRIPT_DIR/../lib/verify-mullion-stage.cmake"
cleanup_stage
trap - EXIT

WORK="$SCRIPT_DIR/.build"
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXXXX")
export WINEPREFIX="$RUN/prefix"
export WINEDEBUG=-all VKD3D_DEBUG=warn
unset WINEDLLOVERRIDES WINEARCH WINEMSYNC WINEESYNC WINEFSYNC
cleanup() {
    timeout 15 "$SERVER" -k >/dev/null 2>&1 || true
    if timeout 15 "$SERVER" -w >/dev/null 2>&1; then
        rm -rf "$RUN"
    else
        echo "Keeping $RUN: wineserver did not stop."
    fi
}
trap cleanup EXIT
mkdir -p "$WINEPREFIX"
echo "Logs: $RUN"
# Skip the Mono/Gecko prompts, which block wineboot when no one is at the display.
if ! WINEDLLOVERRIDES="mscoree,mshtml=" timeout 180 "$WINE" wineboot --init > "$RUN/wineboot.log" 2>&1; then
    cat "$RUN/wineboot.log"
    exit 1
fi

D3DCOMPILER_LIB="-ld3dcompiler"
if [ ! -f "$INSTALLED/d3dcompiler_47.dll" ] && [ -f "$INSTALLED/d3dcompiler_46.dll" ]; then
    D3DCOMPILER_LIB="-ld3dcompiler_46"
fi

pass=0 fail=0
for test in smoke compute triangle mrt depth stencil streamout; do
    source_test="$test"
    case "$test" in mrt|depth|stencil) source_test=triangle ;; esac
    exe="$RUN/d3d12_$test.exe"
    "$PE_CC" -std=gnu23 -O1 -g -Wall "${PE_UBSAN_FLAGS[@]}" "$SCRIPT_DIR/d3d12_$source_test.c" -o "$exe" -ld3d12 "$D3DCOMPILER_LIB"
    status=0
    (cd "$RUN"; timeout 90 "$WINE" "$exe" "$test") > "$RUN/$test.log" 2>&1 || status=$?
    if [ "$status" -eq 0 ] && grep -q 'ALL OK' "$RUN/$test.log"; then
        echo "PASS: $test"; pass=$((pass + 1))
    else
        echo "FAIL: $test (exit $status)"; cat "$RUN/$test.log"
        fail=$((fail + 1))
    fi
done

echo "=== $pass passed, $fail failed ==="
# The EXIT trap stops only this prefix's server, then removes the prefix.
[ "$fail" -eq 0 ]
