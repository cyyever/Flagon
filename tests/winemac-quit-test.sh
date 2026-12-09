#!/usr/bin/env bash
# Exercise the real Cocoa quit state machine with host-only Win32 API doubles.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="${FLAGON_WINEMAC_SOURCE:-$PROJECT_DIR/vendor/proton-wine/dlls/winemac.drv}"
CC="${CC:-$PROJECT_DIR/vendor/llvm23/bin/clang}"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path)}"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"
WORK=$(mktemp -d /private/tmp/flagon-winemac-quit.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
python3 - "$SOURCE/dllmain.c" "$WORK/quit-state.inc" <<'PY'
import json
from pathlib import Path
import sys

source, output = map(Path, sys.argv[1:])
text = source.read_text()
blocks = []
for start, stop in [
    ('struct quit_info {', '#pragma pack(push,1)'),
    ('static void quit_reply(', '/***********************************************************************\n *              get_first_resource'),
]:
    begin = text.index(start)
    end = text.index(stop, begin)
    line = text[:begin].count('\n') + 1
    blocks.append(f'#line {line} {json.dumps(str(source))}\n' + text[begin:end])
output.write_text('\n'.join(blocks))
PY
"$CC" -std=c23 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter \
    -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all \
    -isysroot "$SDKROOT" -I"$WORK" \
    "$PROJECT_DIR/tests/winemac/quit.c" -o "$WORK/quit"
"$WORK/quit" "$@"
