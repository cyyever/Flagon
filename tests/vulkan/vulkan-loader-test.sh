#!/usr/bin/env bash
#
# vulkan-loader-test — can a bottle actually reach a Vulkan driver?
#
#   tests/vulkan/vulkan-loader-test.sh [bottle]
#
# The bundled driver must be discoverable with the user's HOME and with a
# fresh HOME containing no globally registered ICD. The relocation regression
# additionally proves the actual native modules came from the moved app.
# Exit code is the number of failed checks.
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$PROJECT_DIR/tests/lib/bottles.sh"

VK_HEADERS="$PROJECT_DIR/vendor/x86-deps/include"
PROBE_SRC="$PROJECT_DIR/tests/vulkan/vk-instance-ext-test.c"
PROBE_EXE="$PROJECT_DIR/tests/vulkan/vk-instance-ext-test.exe"

failures=0
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
pass() { echo "pass  $*"; }

MINGW_CC="$PROJECT_DIR/vendor/llvm23/bin/i686-w64-mingw32-clang"
[ -x "$FLAGON_WINE" ] || { echo "SKIP: no Wine at $FLAGON_RUNTIME_CONTENTS (run 'cmake --build build/cmake --target all-stack')"; exit 0; }
[ -x "$MINGW_CC" ] ||
    { echo "SKIP: llvm-mingw not found (run 'cmake --build build/cmake --target llvm-mingw')"; exit 0; }
[ -f "$VK_HEADERS/vulkan/vulkan.h" ] ||
    { echo "SKIP: no vulkan headers at $VK_HEADERS (run 'cmake --build build/cmake --target x86-deps')"; exit 0; }

# One bottle is enough: ICD discovery is per-process.
select_bottles "$@"
BOTTLE="${bottles[0]}"
echo "bottle: $(basename "$BOTTLE")"

# 32-bit: that is what a 32-bit game's DXVK runs as.
if [ ! -f "$PROBE_EXE" ] || [ "$PROBE_SRC" -nt "$PROBE_EXE" ]; then
    "$MINGW_CC" -O2 -I "$VK_HEADERS" -o "$PROBE_EXE" "$PROBE_SRC" || exit 1
fi

# NOT a mirror of Wine.constructWineEnvironment(): only what can change where
# the loader looks. The rest of Flagon's list cannot affect an ICD search.
run_probe() {  # $@ = extra `env` assignments
    env -i "$@" WINEPREFIX="$BOTTLE" WINEDEBUG=-all "$FLAGON_WINE" "$PROBE_EXE" 2>/dev/null
}

echo "=== 1. with HOME, as a shipped launch has it ==="
out_with=$(run_probe HOME="$HOME"); rc_with=$?
echo "$out_with" | sed -n '/instance extensions offered/,$p' | sed 's/^/    /'
if [ "$rc_with" -eq 0 ]; then
    pass "a driver is reachable and vkCreateInstance succeeds"
else
    fail "no usable Vulkan driver even with HOME set ($rc_with failed check(s) in the probe)"
    echo "      Rebuild and install Flagon with its complete runtime bundle."
fi

echo
EMPTY_HOME="$(mktemp -d "${TMPDIR:-/private/tmp}/flagon-vulkan-home.XXXXXX")"
trap 'rm -rf "$EMPTY_HOME"' EXIT
echo "=== 2. isolated HOME without a registered ICD ==="
out_without=$(run_probe HOME="$EMPTY_HOME"); rc_without=$?
echo "$out_without" | sed -n '/instance extensions offered/,/VK_KHR_win32_surface/p' | sed 's/^/    /'
# A nonzero exit is not enough: a bug in this script exits nonzero too. Require
# the probe's own output as proof it ran.
if ! echo "$out_without" | grep -q 'instance extensions offered'; then
    fail "the probe never ran with isolated HOME, so this arm proves nothing"
    echo "      Output was:"
    echo "$out_without" | sed 's/^/      /'
elif [ "$rc_without" -eq 0 ]; then
    pass "bundle ICD works without a user registration"
else
    fail "the bundled Vulkan driver is unavailable with an isolated HOME"
fi

echo
echo "$failures failed check(s)"
exit "$failures"
