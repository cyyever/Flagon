#!/usr/bin/env bash
# tests/wine-fs-tests.sh — Compile and run Wine's official ntdll & kernel32
# filesystem/directory test suites against the installed Flagon Proton Wine.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WINE_DIR="${WINE_DIR:-$HOME/Library/Application Support/dev.cyyever.Flagon/Libraries/Wine}"
CC="$ROOT_DIR/vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang"

if [ ! -x "$WINE_DIR/bin/wine" ]; then
  echo "error: Wine not installed at $WINE_DIR" >&2
  exit 1
fi
if [ ! -x "$CC" ]; then
  echo "error: llvm-mingw23 compiler not found at $CC" >&2
  exit 1
fi

TMPDIR_WORK="$(mktemp -d /tmp/flagon-wine-fs-tests.XXXXXX)"
TMPPFX="$TMPDIR_WORK/pfx"
mkdir -p "$TMPPFX"
trap 'WINEPREFIX="$TMPPFX" "$WINE_DIR/bin/wineserver" -k 2>/dev/null || true; rm -rf "$TMPDIR_WORK"' EXIT

CLANG_RES="$("$CC" -print-resource-dir)"
RT_BUILTINS="$("$CC" --no-default-config -target x86_64-w64-mingw32 -print-libgcc-file-name)"
CFLAGS=(
  --no-default-config -target x86_64-w64-mingw32 -fuse-ld=lld -nostdinc
  -isystem "$ROOT_DIR/vendor/proton-wine/build/include"
  -isystem "$ROOT_DIR/vendor/proton-wine/include"
  -isystem "$ROOT_DIR/vendor/proton-wine/include/msvcrt"
  -isystem "$CLANG_RES/include"
  -D__WINESRC__ -D_UCRT -DUSE_COMPILER_EXCEPTIONS -DWINE_NO_TRACE_MSGS -D_WIN32_WINNT=0x0a00
  -O2 -Wno-format -Wno-deprecated-declarations -Wno-tautological-compare
)
LIBS=(
  -L"$ROOT_DIR/vendor/proton-wine/build/dlls/ntdll/x86_64-windows"
  -L"$ROOT_DIR/vendor/proton-wine/build/dlls/kernel32/x86_64-windows"
  -L"$ROOT_DIR/vendor/proton-wine/build/dlls/user32/x86_64-windows"
  -L"$ROOT_DIR/vendor/proton-wine/build/dlls/advapi32/x86_64-windows"
  -L"$ROOT_DIR/vendor/proton-wine/build/dlls/ucrtbase/x86_64-windows"
  -L"$ROOT_DIR/vendor/proton-wine/build/dlls/winecrt0/x86_64-windows"
  -lwinecrt0 -luser32 -ladvapi32 -lkernel32 -lntdll -lucrtbase "$RT_BUILTINS"
)

build_test() {
  local src="$1" fn="$2" out="$3"
  cat > "$TMPDIR_WORK/list_${out}.c" <<EOF
#include <windows.h>
#define STANDALONE
#include "wine/test.h"
extern void func_${fn}(void);
const struct test winetest_testlist[] = { { "${fn}", func_${fn} }, { 0, 0 } };
EOF
  "$CC" "${CFLAGS[@]}" -c "$src" -o "$TMPDIR_WORK/${out}.o"
  "$CC" "${CFLAGS[@]}" -c "$TMPDIR_WORK/list_${out}.c" -o "$TMPDIR_WORK/list_${out}.o"
  "$CC" --no-default-config -target x86_64-w64-mingw32 -fuse-ld=lld -nostdlib \
    "$TMPDIR_WORK/${out}.o" "$TMPDIR_WORK/list_${out}.o" \
    -o "$TMPDIR_WORK/${out}.exe" "${LIBS[@]}"
}

echo "=== Compiling Wine official FS test suites ==="
build_test "$ROOT_DIR/vendor/proton-wine/dlls/ntdll/tests/directory.c" directory ntdll_directory
build_test "$ROOT_DIR/vendor/proton-wine/dlls/kernel32/tests/directory.c" directory kernel32_directory
build_test "$ROOT_DIR/vendor/proton-wine/dlls/ntdll/tests/file.c" file ntdll_file
build_test "$ROOT_DIR/vendor/proton-wine/dlls/kernel32/tests/file.c" file kernel32_file

export WINEPREFIX="$TMPPFX" WINEDEBUG=-all WINESHMRPC="${WINESHMRPC:-1}" WINEMSYNC="${WINEMSYNC:-1}"
"$WINE_DIR/bin/wine" wineboot --init >/dev/null 2>&1 || true
"$WINE_DIR/bin/wineserver" -w

fail=0
for t in ntdll_directory kernel32_directory; do
  echo "=== RUN $t ==="
  out="$("$WINE_DIR/bin/wine" "$TMPDIR_WORK/${t}.exe" 2>&1 || true)"
  echo "$out" | grep -E "Test failed:|tests executed" | tail -n 20
  if echo "$out" | grep -q "Test failed:"; then
    fail=1
  fi
done

for t in ntdll_file kernel32_file; do
  echo "=== RUN $t ==="
  out="$("$WINE_DIR/bin/wine" "$TMPDIR_WORK/${t}.exe" 2>&1 || true)"
  echo "$out" | grep -E "Test failed:|tests executed" | tail -n 30
done

exit "$fail"
