#!/usr/bin/env bash
# Native host sanitizer regression suite (ASan+UBSan+LSan) directly extracting
# and exercising real production fixes from vendor/proton-wine discovered via
# clang-tidy Static Analyzer + bugprone audit:
#   1. winebus.sys/bus_sdl.c       - condition_count min(..., 3) stack/OOB fix
#   2. ntdll/unix/system.c         - cf_to_string() 1-byte buffer overflow & size==0
#   3. winemac.drv/clipboard.c     - get_format_entries() CFDataRef leak & NULL guard
#   4. winemac.drv/macdrv_main.c   - load_strings() CFNumber/CFString leak
#   5. ntdll/unix/loadorder.c      - EAC heap UAF + 3 module heap leaks
#   6. ntdll/unix/file.c           - resolve_reparse_point() collapsed_len==0 underflow
#   7. ntdll/unix/socket.c         - sock_transmit() uninit file_fd & premature close()
#   8. server/sock.c               - IOCTL_AFD_WINE_MESSAGE_SELECT sizeof(*params)
#   9. win32u/vulkan.c             - parse_instance_extensions(NULL) deref
#  10. opengl32/unix_wgl.c         - flush_context() swapped &draw/&read + NULL draw
#  11. win32u/path.c               - PATH_WidenPath malformed stroke & OOM leak
#  12. nsiproxy.sys/tcp.c          - tcp_all_enumerate_all() server error leak/return
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WINE_SRC="${FLAGON_PROTON_WINE_SOURCE:-$PROJECT_DIR/vendor/proton-wine}"
CC="${CC:-$PROJECT_DIR/vendor/llvm23/bin/clang}"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)}"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"

[ -x "$CC" ] || { echo "ERROR: vendor LLVM23 clang not found at $CC" >&2; exit 1; }
[ -d "$WINE_SRC/dlls" ] || { echo "SKIP: vendor/proton-wine not present"; exit 0; }

WORK="$(mktemp -d /private/tmp/flagon-proton-tidy-bugs.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

# 1. bus_sdl.c: real sdl_device_physical_effect_update()
awk '
    /^static NTSTATUS sdl_device_physical_effect_update\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/winebus.sys/bus_sdl.c" > "$WORK/bus-sdl-update.inc"

# 2. ntdll/unix/system.c: real cf_to_string()
awk '
    /^static void cf_to_string\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/ntdll/unix/system.c" > "$WORK/system-cf-to-string.inc"

# 3. winemac.drv/clipboard.c: real get_format_entries()
awk '
    /^struct format_entry \*get_format_entries\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/winemac.drv/clipboard.c" > "$WORK/clipboard-entries.inc"

# 4. winemac.drv/macdrv_main.c: real load_strings()
awk '
    /^static void load_strings\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/winemac.drv/macdrv_main.c" > "$WORK/macdrv-load-strings.inc"

# 5. ntdll/unix/loadorder.c: real EAC loadorder block
awk '
    /^    if \(!\(module = malloc\( \(len \+ 2\) \* sizeof\(WCHAR\) \)\)\) return ret;$/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^    \}$/ && emit && saw_eac { emit = 0 }
    /easyanticheat_x86W/ && emit { saw_eac = 1 }
' "$WINE_SRC/dlls/ntdll/unix/loadorder.c" > "$WORK/loadorder-eac.inc"

# 6. ntdll/unix/file.c: real resolve_reparse_point() remainder join
awk '
    /^            if \(remainder_len\)$/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^            new_nt_name\[collapsed_len \+ remainder_len\] = 0;$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/ntdll/unix/file.c" > "$WORK/file-reparse-join.inc"

# 7. ntdll/unix/socket.c: real sock_transmit()
awk '
    /^static NTSTATUS sock_transmit\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/ntdll/unix/socket.c" > "$WORK/socket-transmit.inc"

# 8. server/sock.c: real IOCTL_AFD_WINE_MESSAGE_SELECT case
awk '
    /^    case IOCTL_AFD_WINE_MESSAGE_SELECT:$/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^    \}$/ && emit { emit = 0 }
' "$WINE_SRC/server/sock.c" > "$WORK/server-sock-msg-select.inc"

# 9. win32u/vulkan.c: real parse_instance_extensions()
awk '
    /^static void parse_instance_extensions\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/win32u/vulkan.c" > "$WORK/vulkan-parse-ext.inc"

# 10. opengl32/unix_wgl.c: real flush_context()
awk '
    /^static void flush_context\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^\}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/opengl32/unix_wgl.c" > "$WORK/opengl-flush-context.inc"

# 11. win32u/path.c: real PATH_WidenPath stroke splitting loop
awk '
    /^    for\(i = 0, j = 0; i < flat_path->count; i\+\+, j\+\+\) \{$/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^    \}$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/win32u/path.c" > "$WORK/path-widen-loop.inc"

# 12. nsiproxy.sys/tcp.c: real SERVER_START_REQ( get_tcp_connections ) block
awk '
    /^    SERVER_START_REQ\( get_tcp_connections \)$/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
    /^    SERVER_END_REQ;$/ && emit { emit = 0 }
' "$WINE_SRC/dlls/nsiproxy.sys/tcp.c" > "$WORK/nsiproxy-tcp-req.inc"

for inc in \
    bus-sdl-update.inc \
    system-cf-to-string.inc \
    clipboard-entries.inc \
    macdrv-load-strings.inc \
    loadorder-eac.inc \
    file-reparse-join.inc \
    socket-transmit.inc \
    server-sock-msg-select.inc \
    vulkan-parse-ext.inc \
    opengl-flush-context.inc \
    path-widen-loop.inc \
    nsiproxy-tcp-req.inc; do
    if [ ! -s "$WORK/$inc" ]; then
        echo "FAIL: failed to extract $inc from $WINE_SRC" >&2
        exit 1
    fi
done

"$CC" -std=gnu23 -O1 -g -fno-omit-frame-pointer \
    -Wall -Wextra -Werror -Wno-unused-parameter -Wno-missing-field-initializers -Wno-sign-compare -Wno-unused-function -Wno-unused-variable \
    -fsanitize=address,undefined -fno-sanitize-recover=all \
    -isysroot "$SDKROOT" -I"$WORK" \
    "$PROJECT_DIR/tests/proton-tidy-bugs-host-test.c" \
    -framework CoreFoundation -lpthread \
    -o "$WORK/proton-tidy-bugs-asan"

"$WORK/proton-tidy-bugs-asan"
echo "PASS: proton_tidy_bugs_host_sanitizers (address,undefined + LSan)"
