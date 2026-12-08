#!/usr/bin/env bash
#
# tests/dxvk-host-sanitizers.sh — build and run host regression tests for DXVK's
# src/util/ helpers under LLVM ASan+UBSan+LSan and TSan in C++26, required by
# the cyyever/dxvk fork.
#
# DXVK upstream has no unit tests and its CI never uses Clang or sanitizers, so
# bugs like the racy Lazy<T> can be checked here. The fixes live in the
# pinned cyyever/dxvk fork and tracked patches/dxvk backports; see
# tests/dxvk/util_regression.cpp for what each check guards.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"
DXVK="$PROJECT_DIR/vendor/dxvk"
[ -d "$DXVK/src/util" ] || { echo "SKIP: vendor/dxvk not present"; exit 0; }

CXX="$PROJECT_DIR/vendor/llvm23/bin/clang++"
[ -x "$CXX" ] || { echo "ERROR: vendor LLVM23 is required for ASan + UBSan + LSan" >&2; exit 1; }
SDK="$(xcrun --show-sdk-path)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-dxvk-san.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Compile the real platform-independent matcher without the surrounding Win32
# APIs. Fail explicitly if its source boundaries change.
python3 - "$DXVK/src/util/util_env.cpp" "$WORK/dxvk-env-matcher.h" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
start = "  size_t matchFileExtension("
end = "  std::string getExeName("
if source.count(start) != 1 or source.count(end) != 1:
    raise RuntimeError("DXVK matcher changed; update the extraction boundaries")
matcher = source[source.index(start):source.index(end)]
Path(sys.argv[2]).write_text(
    "#include <numeric>\n#include <string>\nnamespace dxvk::env {\n" + matcher + "}\n")
PY

SRC="$PROJECT_DIR/tests/dxvk/util_regression.cpp"
BASE=(-arch arm64 -isysroot "$SDK" -O1 -g -fno-omit-frame-pointer
      -Wno-deprecated-declarations -I"$DXVK/src" -I"$DXVK/include" -I"$WORK")

for std in c++26; do
    "$CXX" "${BASE[@]}" -std="$std" -fsanitize=address,undefined -fno-sanitize-recover=all \
        "$SRC" -o "$WORK/asan-$std"
    UBSAN_OPTIONS="${UBSAN_OPTIONS:+$UBSAN_OPTIONS:}print_stacktrace=1:halt_on_error=1" \
        ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}detect_leaks=1:detect_stack_use_after_return=1:halt_on_error=1" "$WORK/asan-$std" >/dev/null

    "$CXX" "${BASE[@]}" -std="$std" -fsanitize=thread "$SRC" -o "$WORK/tsan-$std"
    TSAN_OPTIONS="halt_on_error=1" "$WORK/tsan-$std" >/dev/null

    echo "PASS: dxvk/util_regression ($std: ASan+UBSan+LSan + TSan)"
done

# Exercise the pinned subproject's own VLE cases, including the full-width
# backport applied by BuildDxvk.cmake. A missing backport fails to link.
VLE="$DXVK/subprojects/dxbc-spirv"
"$CXX" "${BASE[@]}" -std=c++26 -I"$VLE" \
    -fsanitize=address,undefined -fno-sanitize-recover=all \
    "$PROJECT_DIR/tests/dxvk/vle_regression.cpp" "$VLE/tests/util/test_util_vle.cpp" \
    -o "$WORK/vle"
UBSAN_OPTIONS="${UBSAN_OPTIONS:+$UBSAN_OPTIONS:}print_stacktrace=1:halt_on_error=1" \
    ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}detect_leaks=1:halt_on_error=1" "$WORK/vle"
echo "PASS: dxbc-spirv/VLE (ASan+UBSan+LSan)"
