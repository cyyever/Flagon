#!/usr/bin/env bash
# Native host sanitizer regression suite (ASan+UBSan+LSan AND TSan) directly
# extracting and stress-testing real production concurrency fixes across
# vendor/proton-wine:
#   - H6:  ntdll/thread.c RtlFlsFree / RtlFlsAlloc / RtlProcessFlsData reentrancy
#   - H8:  ntdll/unix/virtual.c prefer_native_warn_mutex saturation
#   - C2:  winecoreaudio.drv/coreaudio.c ca_device_alive_cb vs unix_release_stream
#   - M9:  winemac.drv/cocoa_app.m cached_using_input_method generation+CAS
#   - L4:  winemac.drv/dllmain.c quit_callback reentrant quit_reply(FALSE)
#   - C3/H13: winebus.sys/bus_sdl.c sdl_device_stop vs event thread & HID haptics
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WINE_SRC="${FLAGON_PROTON_WINE_SOURCE:-$PROJECT_DIR/vendor/proton-wine}"
CC="${CC:-$PROJECT_DIR/vendor/llvm23/bin/clang}"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)}"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"

[ -x "$CC" ] || { echo "ERROR: vendor LLVM23 clang not found at $CC" >&2; exit 1; }
[ -d "$WINE_SRC/dlls" ] || { echo "SKIP: vendor/proton-wine not present"; exit 0; }

WORK="$(mktemp -d /private/tmp/flagon-proton-races.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

# 1. Extract H6: real FLS routines from dlls/ntdll/thread.c
awk '
    /^static unsigned int fls_chunk_size\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    emit { print }
' "$WINE_SRC/dlls/ntdll/thread.c" > "$WORK/fls.inc"

# 2. Extract H8: real prefer_native_warn_mutex block from dlls/ntdll/unix/virtual.c
awk '
    /static pthread_mutex_t prefer_native_warn_mutex/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^        }$/ && emit { emit = 0; next }
    emit { print }
' "$WINE_SRC/dlls/ntdll/unix/virtual.c" > "$WORK/virtual-warn.inc"

# 3. Extract C2: real ca_alive_list + ca_device_alive_cb from dlls/winecoreaudio.drv/coreaudio.c
awk '
    /^static os_unfair_lock ca_alive_list_lock/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^\/\* CA is pulling data from us \*\/$/ { emit = 0 }
    emit { print }
' "$WINE_SRC/dlls/winecoreaudio.drv/coreaudio.c" > "$WORK/coreaudio-alive.inc"

# 4. Extract M9: real cached_using_input_method + invalidate helper from dlls/winemac.drv/cocoa_app.m
awk '
    /^static atomic_uint_least64_t cached_using_input_method/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /keyboardSelectionDidChange:/ { emit = 0 }
    emit { print }
' "$WINE_SRC/dlls/winemac.drv/cocoa_app.m" > "$WORK/winemac-ime-cache.inc"

# 5. Extract L4: real quit_info + quit_reply + quit_callback + macdrv_app_quit_request from dlls/winemac.drv/dllmain.c
awk '
    /^struct quit_info \{$/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^#pragma pack\(push,1\)$/ && emit { emit = 0 }
    /^static void quit_reply\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^static.*get_first_resource/ && emit { emit = 0 }
    emit { print }
' "$WINE_SRC/dlls/winemac.drv/dllmain.c" > "$WORK/winemac-quit.inc"

# 6. Extract C3/H13: real SDL stop / haptics / event handlers from dlls/winebus.sys/bus_sdl.c
awk '
    /^static struct sdl_device \*find_device_from_id\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^static struct sdl_device \*find_device_from_id_and_axis\(/ { emit = 0 }
    /^static NTSTATUS sdl_device_start\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^static const struct hid_device_vtbl sdl_device_vtbl/ { emit = 0 }
    /^static void check_device_effects_state\(/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^static BOOL set_report_from_controller_event\(/ { emit = 0 }
    emit { print }
' "$WINE_SRC/dlls/winebus.sys/bus_sdl.c" > "$WORK/winebus-sdl.inc"

for inc in fls.inc virtual-warn.inc coreaudio-alive.inc winemac-ime-cache.inc winemac-quit.inc winebus-sdl.inc; do
    if [ ! -s "$WORK/$inc" ]; then
        echo "FAIL: failed to extract $inc from $WINE_SRC" >&2
        exit 1
    fi
done

export TSAN_OPTIONS="halt_on_error=1:second_deadlock_stack=1:external_symbolizer_path=$PROJECT_DIR/vendor/llvm23/bin/llvm-symbolizer"

for san in address,undefined thread; do
    "$CC" -std=gnu23 -O1 -g -fno-omit-frame-pointer \
        -Wall -Wextra -Werror -Wno-unused-parameter -Wno-missing-field-initializers -Wno-sign-compare \
        -fsanitize="$san" -fno-sanitize-recover=all \
        -isysroot "$SDKROOT" -I"$WORK" \
        "$PROJECT_DIR/tests/proton-races-host-test.c" \
        -lpthread -o "$WORK/proton-races-$san"
    "$WORK/proton-races-$san"
    echo "PASS: proton_races_host_sanitizers ($san)"
done
