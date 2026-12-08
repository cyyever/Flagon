#!/usr/bin/env bash
# Standalone C++26 x87-to-SSE2 JIT tests; no game process is patched.
# Optional first argument adds the existing extracted game-filter regression.
# Usage: bash tests/rosetta-x87/run-jit.sh [SSFIV.exe] [bottle]
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"
source "$PROJECT_DIR/tests/lib/common.sh"
source "$PROJECT_DIR/tests/lib/bottles.sh"
src="$PROJECT_DIR/tests/rosetta-x87"
jit="$PROJECT_DIR/runtime/x87-jit"
mingw_cc="$PROJECT_DIR/vendor/llvm23/bin/i686-w64-mingw32-clang"
host_cc="$PROJECT_DIR/vendor/llvm23/bin/clang"
host_cxx="$PROJECT_DIR/vendor/llvm23/bin/clang++"
export SDKROOT="$(xcrun --show-sdk-path)"
out=$(mktemp -d "${TMPDIR:-/private/tmp}/flagon-x87-jit.XXXXXX")
echo "Artifacts: $out"
extra=()
if [ "$#" -gt 0 ]; then
    python3 -B "$src/extract.py" "$1" "$out"
    extra=(-DHAVE_ORIGINAL_FILTER -I"$out")
    shift
fi

# Host ASan + UBSan tests for C++26 decoder and block translator (called from C)
"$host_cxx" -isysroot "$SDKROOT" -std=c++26 -O1 -g -Wall -Wextra -Werror -fno-exceptions -fno-rtti \
    -fsanitize=address,undefined -fno-sanitize-recover=all -I"$jit" \
    -c "$jit/decode.cpp" -o "$out/decode-host.o"
"$host_cxx" -isysroot "$SDKROOT" -std=c++26 -O1 -g -Wall -Wextra -Werror -fno-exceptions -fno-rtti \
    -fsanitize=address,undefined -fno-sanitize-recover=all -I"$jit" \
    -c "$jit/block.cpp" -o "$out/block-host.o"
"$host_cc" -isysroot "$SDKROOT" -std=c23 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -fno-sanitize-recover=all -I"$jit" "$src/jit-decode-test.c" \
    "$out/decode-host.o" -o "$out/decode-test"
"$out/decode-test"
"$host_cc" -isysroot "$SDKROOT" -std=c23 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -fno-sanitize-recover=all -I"$jit" "$src/block-test.c" \
    "$out/block-host.o" -o "$out/block-host-test"
"$out/block-host-test"

select_bottles "$@"

# Standalone C++26 i386 static library linked into pure C Wine tests
cmake --preset test -S "$PROJECT_DIR"
cmake --build "$PROJECT_DIR/build/cmake-test" --target x87-jit -j 1
x87_lib="$PROJECT_DIR/build/cmake-test/runtime/x87-jit/libx87jit-i386.a"
"$mingw_cc" -std=c23 -O2 -Wall -Wextra -Werror -msse2 -mfpmath=sse \
    -I"$jit" ${extra[@]+"${extra[@]}"} "$src/jit-test.c" "$src/jit-patterns.S" "$src/abi.S" \
    "$x87_lib" -o "$out/jit-test.exe"
# Keep the differential samples in a DLL: ntdll accelerates the main executable
# before main(), which would otherwise overwrite our unmodified x87 baseline.
for test in block auto; do
    "$mingw_cc" -std=c23 -O2 -Wall -Wextra -Werror -msse2 -mfpmath=sse \
        -shared -Wl,--export-all-symbols -Dmain=flagon_test_main \
        -I"$jit" "$src/$test-test.c" "$src/block-patterns.S" \
        "$x87_lib" -o "$out/$test-test.dll"
done
"$mingw_cc" -std=c23 -O2 -Wall -Wextra -Werror \
    "$src/dll-test-runner.c" -o "$out/dll-test-runner.exe"

eval "$(bottle_shellenv "${bottles[0]}")"
WINEDEBUG=-all wine "$out/jit-test.exe" | tee "$out/results.log"
WINEDEBUG=-all wine "$out/dll-test-runner.exe" "$out/block-test.dll" | tee "$out/block-results.log"
WINEDEBUG=-all wine "$out/dll-test-runner.exe" "$out/auto-test.dll" | tee "$out/auto-results.log"

if [ "${#extra[@]}" -gt 0 ]; then
    "$mingw_cc" -std=c23 -O2 -Wall -Wextra -Werror -msse2 -mfpmath=sse \
        -I"$jit" ${extra[@]+"${extra[@]}"} "$src/live-test.c" "$src/jit-patterns.S" \
        "$src/jit-transparent.S" "$x87_lib" \
        -o "$out/live-test.exe"
    WINEDEBUG=-all wine "$out/live-test.exe" --selftest | tee "$out/live-results.log"
fi
