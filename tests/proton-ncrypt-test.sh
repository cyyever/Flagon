#!/usr/bin/env bash
#
# proton-ncrypt-test.sh — Compile and run Wine's dlls/ncrypt/tests/ncrypt.c
# suite against Flagon's bundled Wine runtime, verifying RSA/ECDSA/ECDH/DSA/DH
# routing, secret agreement + key derivation, and named key disk persistence.
#
# Usage: tests/proton-ncrypt-test.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/tests/lib/common.sh"
WINE="$FLAGON_WINE"
WS="${WINESERVER:-$FLAGON_WINESERVER}"
NCRYPT_TEST_SRC="$PROJECT_DIR/vendor/proton-wine/dlls/ncrypt/tests/ncrypt.c"

[ -x "$WINE" ] || { echo "SKIP: Wine not found at $WINE"; exit 0; }
[ -f "$NCRYPT_TEST_SRC" ] || { echo "SKIP: ncrypt test source not found at $NCRYPT_TEST_SRC"; exit 0; }

PE_CC64=""
if [ -x "$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang" ]; then
    PE_CC64="$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang"
elif command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    PE_CC64="$(command -v x86_64-w64-mingw32-gcc)"
else
    echo "SKIP: x86_64 MinGW compiler not found"
    exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-ncrypt-test.XXXXXX")"
cleanup() {
    WINEPREFIX="$WORK/pfx" "$WS" -k >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cat > "$WORK/testlist.c" <<'EOF'
#define STANDALONE
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include "wine/test.h"
extern void func_ncrypt(void);
const struct test winetest_testlist[] = {
    { "ncrypt", func_ncrypt },
    { 0, 0 }
};
const char *__cdecl __wine_dbg_strdup(const char *str)
{
    static char bufs[16][512];
    static int idx = 0;
    char *dst = bufs[idx++ & 15];
    if (!str) return "(null)";
    snprintf(dst, 512, "%s", str);
    return dst;
}
EOF

echo "=== 1. Compile Proton dlls/ncrypt/tests/ncrypt.c ==="
"$PE_CC64" -O2 -Wl,--allow-multiple-definition \
    -isystem "$PROJECT_DIR/vendor/proton-wine/build/include" \
    -isystem "$PROJECT_DIR/vendor/proton-wine/include" \
    -o "$WORK/ncrypt_test.exe" \
    "$WORK/testlist.c" "$NCRYPT_TEST_SRC" \
    -lncrypt -lbcrypt -lcrypt32 -lkernel32

mkdir -p "$WORK/pfx"
echo "=== 2. Run ncrypt conformance & persistence tests ==="
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all \
    "$WINE" cmd /c exit 0 >/dev/null 2>&1 || true

rc=0
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all \
    perl -e 'alarm 45; exec @ARGV' "$WINE" "$WORK/ncrypt_test.exe" ncrypt \
    >"$WORK/ncrypt.out" 2>"$WORK/ncrypt.err" || rc=$?

cat "$WORK/ncrypt.out"
if [ "$rc" -ne 0 ]; then
    echo "FAIL: ncrypt test failed (exit=$rc)" >&2
    cat "$WORK/ncrypt.err" >&2
    exit 1
fi
grep -q "0 failures" "$WORK/ncrypt.out" || {
    echo "FAIL: ncrypt test reported failures" >&2
    exit 1
}

echo "PASS: proton_ncrypt"
