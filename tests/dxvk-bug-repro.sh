#!/usr/bin/env bash
# Run regressions against the pinned DXVK sources.
# Native DirectX headers and production thread.cpp/sync_scoped.cpp are used.
# Rendering cases test flag accumulation and SWVP naming expressions only,
# not the surrounding GPU feature selection or command submission.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/lib/sanitizers.sh"
DXVK="$ROOT/vendor/dxvk"
[ "$#" -eq 0 ] || { echo "Usage: $0" >&2; exit 2; }
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)}"
CXX="${CXX:-$ROOT/vendor/llvm23/bin/clang++}"
[ -x "$CXX" ] || { echo "ERROR: LLVM clang++ required" >&2; exit 1; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/dxvk-repro.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Extract the real flag assignments and name expression, not copies in tests.
# Fail closed if their shape changes: maintain the harness alongside the source.
extract_expressions() {
    local context="$DXVK/src/dxvk/dxvk_context.cpp" swvp="$DXVK/src/d3d9/d3d9_swvp_emu.cpp"
    local local_flag secondary_flag name_expr
    local_flag="$(sed -n '/renderingInfo.flags .*VK_RENDERING_LOCAL_READ_CONCURRENT_ACCESS_CONTROL_BIT_KHR;/p' "$context")"
    secondary_flag="$(sed -n '/renderingInfo.flags .*VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT;/p' "$context")"
    name_expr="$(sed -n 's/.*\(str::format("unused".*\.c_str()\).*/dxvk::\1/p' "$swvp")"
    for expression in "$local_flag" "$secondary_flag" "$name_expr"; do
        [ -n "$expression" ] && [ "$(printf '%s\n' "$expression" | wc -l | tr -d ' ')" -eq 1 ] || {
            echo "ERROR: production expression changed; update extraction harness" >&2; exit 1;
        }
    done
    cat > "$WORK/production_expressions.h" <<HEADER
inline VkRenderingFlags productionRenderingFlags(bool local, bool secondary) {
  VkRenderingInfo renderingInfo{};
  if (local) { $local_flag }
  if (secondary) { $secondary_flag }
  return renderingInfo.flags;
}
inline std::string productionUnusedName(uint32_t unusedCount) {
  return std::string($name_expr);
}
HEADER
}
BASE=(-std=c++26 -O1 -g -fno-omit-frame-pointer -Wno-macro-redefined
      -Wno-deprecated-declarations -I"$WORK" -I"$DXVK/src"
      -I"$DXVK/include/native/windows" -I"$DXVK/include/native/directx"
      -I"$DXVK/include" -I"$DXVK/include/vulkan/include")
build() {
    local sanitizer="$1" output="$2"
    "$CXX" "${BASE[@]}" -fsanitize="$sanitizer" -fno-sanitize-recover=all \
        "$ROOT/tests/dxvk/bug_repro.cpp" "$DXVK/src/util/thread.cpp" \
        "$DXVK/src/util/sync/sync_scoped.cpp" -o "$output"
}
export ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}detect_leaks=1:halt_on_error=1:detect_stack_use_after_return=1"
export UBSAN_OPTIONS="${UBSAN_OPTIONS:+$UBSAN_OPTIONS:}halt_on_error=1:print_stacktrace=1"
export TSAN_OPTIONS=halt_on_error=1
extract_expressions
build address,undefined "$WORK/fixed"
for test in align guard-move guard-self-move sampler rendering swvp; do
    "$WORK/fixed" "$test"
done
build thread "$WORK/fixed-tsan"
"$WORK/fixed-tsan" lazy

# dxbc-spirv IR pass regressions (ASan + UBSan + LSan)
DXBC="$DXVK/subprojects/dxbc-spirv"
"$CXX" -std=c++26 -O1 -g -fno-omit-frame-pointer -Wno-deprecated-declarations -I"$DXBC" \
    -fsanitize=address,undefined -fno-sanitize-recover=all \
    "$ROOT/tests/dxvk/dxbc_spirv_repro.cpp" \
    "$DXBC/ir/ir.cpp" \
    "$DXBC/ir/ir_builder.cpp" \
    "$DXBC/ir/ir_utils.cpp" \
    "$DXBC/ir/ir_dominance.cpp" \
    "$DXBC/ir/ir_divergence.cpp" \
    "$DXBC/ir/ir_disasm.cpp" \
    "$DXBC/ir/passes/ir_pass_lower_consume.cpp" \
    "$DXBC/ir/passes/ir_pass_scalarize.cpp" \
    "$DXBC/ir/passes/ir_pass_propagate_resource_types.cpp" \
    "$DXBC/util/util_log.cpp" \
    "$DXBC/util/util_float16.cpp" \
    -o "$WORK/dxbc-spirv-repro"
"$WORK/dxbc-spirv-repro"
