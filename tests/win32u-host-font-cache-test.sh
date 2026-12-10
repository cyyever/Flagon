#!/usr/bin/env bash
# Exercise the real win32u volatile host-font session cache under ASan + UBSan.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="${FLAGON_WIN32U_SOURCE:-$PROJECT_DIR/vendor/proton-wine/dlls/win32u}"
CC="${CC:-$PROJECT_DIR/vendor/llvm23/bin/clang}"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path)}"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"
WORK=$(mktemp -d /private/tmp/flagon-win32u-font-cache.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

awk '
    /#define HOST_FONT_CACHE_MAGIC/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /\/\* font links \*\// { emit = 0 }
    /^static BOOL host_font_cache_present\(void\)/ { emit = 1; printf "#line %d \"%s\"\n", NR, FILENAME }
    /^INT WINAPI NtGdiAddFontResourceW/ { emit = 0 }
    emit { print }
' "$SOURCE/font.c" > "$WORK/host-font-cache.inc"

if [ ! -s "$WORK/host-font-cache.inc" ]; then
    echo "FAIL: could not extract host font cache from $SOURCE/font.c" >&2
    exit 1
fi

for san in address,undefined thread; do
    "$CC" -std=c23 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -Wno-missing-field-initializers \
        -fno-omit-frame-pointer -fsanitize="$san" -fno-sanitize-recover=all \
        -isysroot "$SDKROOT" -I"$WORK" \
        "$PROJECT_DIR/tests/win32u/host-font-cache.c" -o "$WORK/host-font-cache-$san"
    TSAN_OPTIONS="halt_on_error=1" "$WORK/host-font-cache-$san" "$@"
    echo "PASS: win32u_host_font_cache ($san)"
done
