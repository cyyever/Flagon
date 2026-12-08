#!/usr/bin/env bash
#
# tests/wine-shm-rpc-abi.sh — Build and run Wine macOS SHM RPC ABI & Dekker
# wakeup concurrency tests under ASan+UBSan+LSan and TSan, plus verify
# arm64/x86_64 cross-arch static_assert parity.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"
WINE_INC="$PROJECT_DIR/vendor/proton-wine/include"
[ -f "$WINE_INC/wine/shm_rpc_abi.h" ] || { echo "SKIP: vendor/proton-wine shm_rpc_abi.h not present"; exit 0; }

CC="$PROJECT_DIR/vendor/llvm23/bin/clang"
[ -x "$CC" ] || { echo "ERROR: vendor LLVM23 is required for ASan + UBSan + LSan" >&2; exit 1; }

SDK="$(xcrun --show-sdk-path)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-shm-rpc-abi.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# 1. Verify cross-arch ABI parity (arm64 wineserver <-> x86_64 Rosetta ntdll)
for arch in arm64 x86_64; do
    "$CC" -std=gnu23 -O2 -Wall -Wextra -Werror -arch "$arch" -isysroot "$SDK" \
        -I"$WINE_INC" -c "$PROJECT_DIR/tests/shm-rpc-abi-test.c" -o "$WORK/abi_${arch}.o"
done

# 2. Strict ASan + UBSan + LSan
"$CC" -std=gnu23 -O1 -g -fno-omit-frame-pointer -Wall -Wextra -Werror -arch arm64 -isysroot "$SDK" \
    -I"$WINE_INC" -fsanitize=address,undefined -fno-sanitize-recover=all \
    "$PROJECT_DIR/tests/shm-rpc-abi-test.c" -o "$WORK/abi-asan"
ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}detect_leaks=1:halt_on_error=1:exitcode=77" \
    UBSAN_OPTIONS="${UBSAN_OPTIONS:+$UBSAN_OPTIONS:}print_stacktrace=1:halt_on_error=1" "$WORK/abi-asan"

# 3. TSan (8 client threads + 1 server thread Dekker wakeup stress)
"$CC" -std=gnu23 -O1 -g -fno-omit-frame-pointer -Wall -Wextra -Werror -arch arm64 -isysroot "$SDK" \
    -I"$WINE_INC" -fsanitize=thread \
    "$PROJECT_DIR/tests/shm-rpc-abi-test.c" -o "$WORK/abi-tsan"
TSAN_OPTIONS="halt_on_error=1:second_deadlock_stack=1" "$WORK/abi-tsan"
echo "PASS: wine_shm_rpc_abi (arm64+x86_64 ABI + ASan+UBSan+LSan + TSan)"
