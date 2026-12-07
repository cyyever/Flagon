#!/usr/bin/env bash
#
# tests/wine-shm-rpc-bench.sh — Compile and run the end-to-end Win32 wineserver
# IPC A/B benchmark (WINESHMRPC=0 pipe vs WINESHMRPC=1 macOS SHM+ulock+Mach).
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/tests/lib/common.sh"
MINGW_CC="$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang"

if [ ! -x "$FLAGON_WINE" ]; then
    echo "ERROR: Wine not found at $FLAGON_WINE" >&2
    exit 1
fi
if [ ! -x "$MINGW_CC" ]; then
    echo "ERROR: vendor/llvm23 PE compiler not found at $MINGW_CC" >&2
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-shm-rpc-bench.XXXXXX")"
trap 'WINEPREFIX="$WORK/prefix" "$FLAGON_WINESERVER" -k 2>/dev/null || true; rm -rf "$WORK"' EXIT

"$MINGW_CC" -O2 "$PROJECT_DIR/tests/wine-shm-rpc-bench.c" -luser32 -ladvapi32 -o "$WORK/bench.exe"

mkdir -p "$WORK/prefix"
# Warm prefix initialization once so benchmark measures steady-state RPCs only.
WINEPREFIX="$WORK/prefix" WINEDEBUG=-all WINESHMRPC=0 "$FLAGON_WINE" wineboot -u >/dev/null 2>&1 || true
WINEPREFIX="$WORK/prefix" "$FLAGON_WINESERVER" -k 2>/dev/null || true

echo "=== BASELINE: WINESHMRPC=0 (classic Wine pipe IPC) ==="
WINEPREFIX="$WORK/prefix" WINEDEBUG=-all WINESHMRPC=0 "$FLAGON_WINE" "$WORK/bench.exe"
WINEPREFIX="$WORK/prefix" "$FLAGON_WINESERVER" -k 2>/dev/null || true

echo "=== OPTIMIZED: WINESHMRPC=1 (macOS SHM + ulock + EVFILT_MACHPORT) ==="
WINEPREFIX="$WORK/prefix" WINEDEBUG=-all WINESHMRPC=1 "$FLAGON_WINE" "$WORK/bench.exe"
WINEPREFIX="$WORK/prefix" "$FLAGON_WINESERVER" -k 2>/dev/null || true
