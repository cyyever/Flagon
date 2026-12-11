#!/usr/bin/env bash
# Native host sanitizer regression suite (ASan+UBSan+LSan) directly extracting
# and testing the real GUI-session background-helper auto-reap state machine
# from vendor/proton-wine/server/process.c and server/window.c.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WINE_SRC="${FLAGON_PROTON_WINE_SOURCE:-$PROJECT_DIR/vendor/proton-wine}"
CC="${CC:-$PROJECT_DIR/vendor/llvm23/bin/clang}"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)}"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"

[ -x "$CC" ] || { echo "ERROR: vendor LLVM23 clang not found at $CC" >&2; exit 1; }
[ -f "$WINE_SRC/server/process.c" ] || { echo "SKIP: vendor/proton-wine/server not present"; exit 0; }

WORK="$(mktemp -d /private/tmp/flagon-wineserver-gui-reap.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

# 1. Extract the real reap/shutdown state machine from server/process.c
awk '
    /^static void cancel_gui_reap_timeout\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^\/\* callback for process sigkill timeout \*\/$/ && emit { emit = 0 }
    emit { print }
' "$WINE_SRC/server/process.c" > "$WORK/process-reap.inc"

# 2. Extract the real make_process_system transition block from server/process.c
awk '
    /^DECL_HANDLER\(make_process_system\)$/ { in_fn = 1 }
    in_fn && /^    if \(!process->is_system\)$/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    emit && /^    \}$/ { emit = 0; in_fn = 0 }
' "$WINE_SRC/server/process.c" > "$WORK/make-process-system.inc"

# 3. Extract the real check_window_gui_process() from server/window.c
awk '
    /^static void check_window_gui_process\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/server/window.c" > "$WORK/window-gui-check.inc"

for inc in process-reap.inc make-process-system.inc window-gui-check.inc; do
    if [ ! -s "$WORK/$inc" ]; then
        echo "FAIL: failed to extract $inc from $WINE_SRC" >&2
        exit 1
    fi
done

"$CC" -std=gnu23 -O1 -g -fno-omit-frame-pointer \
    -Wall -Wextra -Werror -Wno-unused-parameter -Wno-missing-field-initializers -Wno-unused-function \
    -fsanitize=address,undefined -fno-sanitize-recover=all \
    -isysroot "$SDKROOT" -I"$WORK" \
    "$PROJECT_DIR/tests/wineserver-gui-reap-host-test.c" \
    -o "$WORK/wineserver-gui-reap-test"

"$WORK/wineserver-gui-reap-test"
echo "PASS: wineserver_gui_reap_host_sanitizers (address,undefined)"
