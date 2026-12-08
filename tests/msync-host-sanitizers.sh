#!/usr/bin/env bash
set -euo pipefail
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/tests/lib/sanitizers.sh"
WORK=$(mktemp -d /private/tmp/flagon-msync-san.XXXXXX)
echo "MSync host results: $WORK"
python3 - "$ROOT" "$WORK" <<'PY'
from pathlib import Path
import json, sys
root, work = map(Path, sys.argv[1:])
p = root / 'vendor/proton-wine/dlls/ntdll/unix/msync_obj.c'
s = p.read_text()
pieces = []
for start, stop in [('static constexpr unsigned int MSYNC_LIST_BLOCK_SIZE', 'NTSTATUS msync_get_object'),
                    ('NTSTATUS msync_close', 'static inline void signal_all')]:
    a, b = s.index(start), s.index(stop)
    pieces.append(f'#line {s[:a].count(chr(10))+1} {json.dumps(str(p))}\n' + s[a:b])
(work / 'msync-cache.inc').write_text('\n'.join(pieces))
PY
for sanitizer in address,undefined thread; do
    for name in map cache; do
        "$ROOT/vendor/llvm23/bin/clang" -std=gnu23 -O1 -g -fblocks \
            -fsanitize="$sanitizer" -fno-sanitize-recover=all \
            -I"$ROOT/vendor/proton-wine/include" -I"$WORK" \
            "$ROOT/tests/msync-$name-atomics.c" -o "$WORK/$name-$sanitizer"
        TSAN_OPTIONS=halt_on_error=1 UBSAN_OPTIONS="${UBSAN_OPTIONS:+$UBSAN_OPTIONS:}halt_on_error=1" \
            "$WORK/$name-$sanitizer"
    done
done
# Cross-process visibility needs a real shared mapping, separately from TSan.
"$ROOT/vendor/llvm23/bin/clang" -std=gnu23 -O1 -g \
    -fsanitize=address,undefined -fno-sanitize-recover=all \
    -I"$ROOT/vendor/proton-wine/include" "$ROOT/tests/msync-shared-atomics.c" \
    -o "$WORK/shared-address,undefined"
"$WORK/shared-address,undefined"
