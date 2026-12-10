#!/usr/bin/env bash
#
# tests/run-all.sh — Run Flagon's non-interactive automated regression suite.
#
# Exercises host unit tests, environment/loadorder contracts, FFmpeg and
# VideoToolbox hardware decode, Vulkan/D3D12, CoreAudio WASAPI, MSync mixed
# waits, SteamAppId Unix env propagation, foreign-thread VEH fault guard, and
# macOS BSD socket option normalization.
#
# Usage:
#   tests/run-all.sh
#   cmake --preset test && cmake --build build/cmake-test --target check
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path)}"
source "$PROJECT_DIR/tests/lib/sanitizers.sh"
source "$PROJECT_DIR/tests/lib/common.sh"
WINE_PREFIX_BIN="$(dirname "$FLAGON_WINE")"
WINE="$FLAGON_WINE"
WS="${WINESERVER:-$FLAGON_WINESERVER}"
PRODUCT_RUNTIME_CONTENTS="$FLAGON_RUNTIME_CONTENTS"
PRODUCT_WINE="$FLAGON_WINE"
PRODUCT_WINESERVER="$FLAGON_WINESERVER"

PASS=0
FAIL=0
SKIP=0
FAILED_NAMES=()

TMPDIR_PE=""
TMPDIR_SAN=""
cleanup_all() {
    if [ -n "$TMPDIR_PE" ]; then
        WINEPREFIX="$TMPDIR_PE/prefix" "$WS" -k2 >/dev/null 2>&1 || true
        WINEPREFIX="$TMPDIR_PE/prefix" "$WS" -w >/dev/null 2>&1 || true
        rm -rf "$TMPDIR_PE"
    fi
    if [ -n "$TMPDIR_SAN" ]; then
        rm -rf "$TMPDIR_SAN"
    fi
}
trap cleanup_all EXIT

PE_CC64=""
PE_CC32=""
if [ -x "$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang" ]; then
    PE_CC64="$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang"
    PE_OPT_FLAGS=(-std=gnu23 -O1 -g -Wall -Wextra -ftrivial-auto-var-init=zero -fsanitize=undefined -fsanitize-trap=undefined)
elif command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    PE_CC64="$(command -v x86_64-w64-mingw32-gcc)"
    PE_OPT_FLAGS=(-std=gnu23 -O1 -g -Wall -Wextra -ftrivial-auto-var-init=zero -fsanitize=undefined -fsanitize-undefined-trap-on-error)
fi
if [ -x "$PROJECT_DIR/vendor/llvm23/bin/i686-w64-mingw32-clang" ]; then
    PE_CC32="$PROJECT_DIR/vendor/llvm23/bin/i686-w64-mingw32-clang"
elif command -v i686-w64-mingw32-gcc >/dev/null 2>&1; then
    PE_CC32="$(command -v i686-w64-mingw32-gcc)"
fi
if [ -d "$PROJECT_DIR/vendor/proton-wine/build/include" ] && [ -x "$WINE" ]; then
    TMPDIR_SAN="$(mktemp -d /tmp/flagon-reg-san.XXXXXX)"
    SDK="$(xcrun --show-sdk-path)"
    # The bundle loader prefers its adjacent Helpers/wineserver to WINESERVER.
    # Use a private runtime so every child prefix actually gets the instrumented
    # server, including tests which clone the runtime or derive paths themselves.
    cp -cR "${PRODUCT_RUNTIME_CONTENTS%/Contents}" "$TMPDIR_SAN/Game.app"
    export FLAGON_RUNTIME_CONTENTS="$TMPDIR_SAN/Game.app/Contents"
    export FLAGON_WINE="$FLAGON_RUNTIME_CONTENTS/MacOS/wine"
    export FLAGON_WINESERVER="$FLAGON_RUNTIME_CONTENTS/Helpers/wineserver"
    FLAGON_WINE_PE="$FLAGON_RUNTIME_CONTENTS/Resources/Wine"
    FLAGON_WINE_NATIVE="$FLAGON_RUNTIME_CONTENTS/Frameworks"
    WINE="$FLAGON_WINE"
    WINE_PREFIX_BIN="$(dirname "$WINE")"
    SAN_CC="$PROJECT_DIR/vendor/llvm23/bin/clang"
    [ -x "$SAN_CC" ] || { echo "ERROR: vendor LLVM23 is required for ASan + UBSan + LSan" >&2; exit 1; }
    echo "=== [SANITIZERS] Building arm64 wineserver with LLVM ASan + UBSan + LSan ==="
    mkdir -p "$TMPDIR_SAN/ws-obj"
    for f in "$PROJECT_DIR"/vendor/proton-wine/server/*.c; do
        base="$(basename "$f" .c)"
        "$SAN_CC" -arch arm64 -isysroot "$SDK" -std=gnu23 -O1 -g -fno-omit-frame-pointer -ftrivial-auto-var-init=zero \
            -fsanitize=address,undefined,local-bounds,float-divide-by-zero -fno-sanitize-recover=undefined \
            -c -o "$TMPDIR_SAN/ws-obj/${base}.o" "$f" \
            -I"$PROJECT_DIR/vendor/proton-wine/build/server" -I"$PROJECT_DIR/vendor/proton-wine/server" \
            -I"$PROJECT_DIR/vendor/proton-wine/build/include" -I"$PROJECT_DIR/vendor/proton-wine/include" \
            -D__WINESRC__ -DWINE_UNIX_LIB \
            -DBINDIR="\"$WINE_PREFIX_BIN\"" -DDATADIR="\"$FLAGON_WINE_PE/share\"" \
            -fvisibility=hidden -fno-strict-aliasing 2>/dev/null &
    done
    wait
    "$SAN_CC" -arch arm64 -isysroot "$SDK" -fsanitize=address,undefined,local-bounds,float-divide-by-zero \
        -o "$TMPDIR_SAN/wineserver-asan" "$TMPDIR_SAN/ws-obj"/*.o
    cat > "$TMPDIR_SAN/wineserver" <<EOF
#!/bin/sh
export ASAN_OPTIONS="\${ASAN_OPTIONS:+\$ASAN_OPTIONS:}detect_leaks=1:leak_check_at_exit=1:detect_stack_use_after_return=1:strict_string_checks=1:check_initialization_order=1:strict_init_order=1:halt_on_error=1:exitcode=77:verbosity=1:log_path=${TMPDIR_SAN}/wineserver-sanitizer.log"
export LSAN_OPTIONS="\${LSAN_OPTIONS:+\$LSAN_OPTIONS:}detect_leaks=1:leak_check_at_exit=1:exitcode=77:verbosity=1:log_path=${TMPDIR_SAN}/wineserver-sanitizer.log"
export UBSAN_OPTIONS="\${UBSAN_OPTIONS:+\$UBSAN_OPTIONS:}detect_leaks=1:leak_check_at_exit=1:print_stacktrace=1:halt_on_error=1:exitcode=77:verbosity=1:log_path=${TMPDIR_SAN}/wineserver-sanitizer.log"
exec /usr/bin/arch -arm64 /usr/bin/python3 "${PROJECT_DIR}/tests/lib/wineserver-sanitizer.py" "${TMPDIR_SAN}/wineserver-asan" "${TMPDIR_SAN}" "\$@"
EOF
    chmod +x "$TMPDIR_SAN/wineserver"
    cp "$TMPDIR_SAN/wineserver" "$FLAGON_WINESERVER"
    /usr/bin/codesign --force --sign - "$FLAGON_WINESERVER"
    /usr/bin/codesign --force --sign - "$TMPDIR_SAN/Game.app"
    WS="$FLAGON_WINESERVER"
    export WINESERVER="$WS"
    # Exercise automatic server discovery without pre-starting a server. This
    # also guarantees exit-check evidence even if later optional tests skip.
    WINEPREFIX="$TMPDIR_SAN/preflight-prefix" WINEDEBUG=-all \
        "$WINE" cmd /c exit 0 >"$TMPDIR_SAN/preflight.log" 2>&1
    WINEPREFIX="$TMPDIR_SAN/preflight-prefix" "$WS" -k2 || true
    WINEPREFIX="$TMPDIR_SAN/preflight-prefix" "$WS" -w
fi

# Always enable Metal API + GPU Shader Validation across all GPU tests.
export METAL_DEVICE_WRAPPER_TYPE=1
export MTL_DEBUG_LAYER=1
export MTL_DEBUG_LAYER_WARNING_MODE=nslog
export MTL_SHADER_VALIDATION=1

# Enable Khronos Vulkan Validation Layers when built into vendor/vulkan-validation/.
if [ -f "$PROJECT_DIR/vendor/vulkan-validation/VkLayer_khronos_validation.json" ]; then
    export VK_LAYER_PATH="$PROJECT_DIR/vendor/vulkan-validation"
    export VK_INSTANCE_LAYERS="VK_LAYER_KHRONOS_validation"
fi

run_case() {
    local name="$1"
    shift
    printf "\n==================== [TEST] %s ====================\n" "$name"
    local rc=0
    "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo ">>> PASS: $name"
        PASS=$((PASS + 1))
    else
        echo ">>> FAIL: $name (exit=$rc)"
        FAIL=$((FAIL + 1))
        FAILED_NAMES+=("$name")
    fi
}

# 1. Host & script-based regression suites
run_case "env-contract"           bash "$PROJECT_DIR/tests/env-contract-test.sh"
run_case "libfuzzer-smoke"        bash "$PROJECT_DIR/tests/fuzz/run-fuzz.sh"
run_case "mullion-host-sanitizers" bash "$PROJECT_DIR/tests/mullion-host-sanitizers.sh"
run_case "dxvk-host-sanitizers" bash "$PROJECT_DIR/tests/dxvk-host-sanitizers.sh"
run_case "mesa-lru-allocation" python3 "$PROJECT_DIR/tests/mesa-lru-allocation-test.py"
run_case "winemac-host-sanitizers" bash "$PROJECT_DIR/tests/winemac-host-sanitizers.sh"
run_case "msync-host-sanitizers" bash "$PROJECT_DIR/tests/msync-host-sanitizers.sh"
run_case "proton-races-host-sanitizers" bash "$PROJECT_DIR/tests/proton-races-host-sanitizers.sh"
run_case "proton-tidy-bugs-host-sanitizers" bash "$PROJECT_DIR/tests/proton-tidy-bugs-host-sanitizers.sh"
run_case "wine-pem-import" python3 "$PROJECT_DIR/tests/wine-pem-import-test.py"
run_case "winhttp-cookie" python3 "$PROJECT_DIR/tests/winhttp-cookie-test.py"
run_case "wine-tiff-encoder" python3 "$PROJECT_DIR/tests/wine-tiff-encoder-test.py"
run_case "native-wineserver-cache" python3 "$PROJECT_DIR/tests/native-wineserver-cache-test.py"
run_case "proton-configure-cache" python3 "$PROJECT_DIR/tests/proton-configure-cache-test.py"
run_case "steam-d3dcompiler" python3 "$PROJECT_DIR/tests/steam-d3dcompiler-test.py"
run_case "dxvk-bug-repro" bash "$PROJECT_DIR/tests/dxvk-bug-repro.sh"
run_case "dxvk-audit" ruby "$PROJECT_DIR/tests/dxvk/audit/run.rb"
run_case "kosmickrisp-shader-cache" bash "$PROJECT_DIR/tests/vulkan/shader-cache-test.sh"
if [ "${FLAGON_SLOW_TESTS:-0}" = "1" ]; then
    run_case "vulkan-strip-cull"  bash "$PROJECT_DIR/tests/vulkan/strip-cull-test.sh"
else
    echo "SKIP: vulkan-strip-cull (multi-minute GPU stress; set FLAGON_SLOW_TESTS=1 to include)"
    SKIP=$((SKIP + 1))
fi

if [ -x "$WINE" ]; then
    # Inspect the shipped Mach-O contract, not the test-only shell launcher.
    run_case "build-codegen-contract" env FLAGON_RUNTIME_CONTENTS="$PRODUCT_RUNTIME_CONTENTS" \
        FLAGON_WINE="$PRODUCT_WINE" FLAGON_WINESERVER="$PRODUCT_WINESERVER" \
        bash "$PROJECT_DIR/tests/build-codegen-contract-test.sh"
    run_case "loadorder-builtins"            bash "$PROJECT_DIR/tests/loadorder/run.sh"
    run_case "wmvcore-media"                 python3 "$PROJECT_DIR/tests/wmvcore-media-test.py"
    run_case "steam-d3dcompiler-runtime"     python3 "$PROJECT_DIR/tests/steam-d3dcompiler-runtime-test.py"
    run_case "dsound-enumeration"            python3 "$PROJECT_DIR/tests/dsound-enumeration-test.py"
    run_case "audio-coreaudio-vol-route-ev"  bash "$PROJECT_DIR/tests/audio/coreaudio-volume-and-routing-test.sh"
    run_case "audio-coreaudio-acoustic-tap"  bash "$PROJECT_DIR/tests/audio/coreaudio-acoustic-tap-test.sh"
    echo "SKIP: audio-name-growth needs an explicitly selected bottle with an offline audio device; run it separately"
    SKIP=$((SKIP + 1))
    if [ -f "$PROJECT_DIR/cmake/scripts/BuildMullion.cmake" ]; then
        run_case "d3d12-builtins"            bash "$PROJECT_DIR/tests/d3d12/run.sh"
    fi

    # 2. Standalone Win64 PE regression tests in a fresh disposable prefix
    if [ -n "$PE_CC64" ]; then
        TMPDIR_PE="$(mktemp -d /tmp/flagon-reg-pe.XXXXXX)"
        mkdir -p "$TMPDIR_PE/prefix"

        run_pe() {
            local name="$1" src="$2" extra_libs="$3" extra_env="${4:-}"
            local exe="$TMPDIR_PE/${name}.exe"
            # shellcheck disable=SC2086
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/$src" $extra_libs
            if [ -n "$extra_env" ]; then
                # shellcheck disable=SC2086
                env $extra_env WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=-all \
                    perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe"
            else
                WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=-all \
                    perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe"
            fi
        }

        run_case "msync-mixed-wait" \
            run_pe "msync-mixed-wait" "tests/msync-mixed-wait-test.c" "" "WINEMSYNC=1"
        run_case "msync-driver-input" \
            run_pe "msync-driver-input" "tests/msync-driver-input-test.c" "-luser32 -ladvapi32 -lntdll" "WINEMSYNC=1"

        run_msync_multi_wait_stress() {
            local exe="$TMPDIR_PE/msync-multi-wait-stress.exe"
            local port_prefix="$TMPDIR_PE/prefix-msync-ports"
            local srv_prefix="$TMPDIR_PE/prefix-msync-srv"
            mkdir -p "$port_prefix" "$srv_prefix"
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/tests/msync-multi-wait-stress-test.c"
            # 1) Default WINEMSYNC=1 (inproc_sync msync backend) with err+msync regression guard
            local msync_err="$TMPDIR_PE/msync-stress-err.log"
            WINEPREFIX="$TMPDIR_PE/prefix" WINEMSYNC=1 WINEDEBUG=-all,err+msync \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" 2>"$msync_err"
            if grep -q "err:msync:" "$msync_err"; then
                echo "FAIL: unexpected err:msync: lines during WINEMSYNC=1 multi-wait stress:"
                grep "err:msync:" "$msync_err" | head -10
                return 1
            fi
            # 2) Server-side baseline (WINEMSYNC=0) in its own prefix
            WINEPREFIX="$srv_prefix" WINEMSYNC=0 WINEDEBUG=-all \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe"
            WINEPREFIX="$srv_prefix" "$WS" -k2 >/dev/null 2>&1 || true
            WINEPREFIX="$srv_prefix" "$WS" -w >/dev/null 2>&1 || true
            # 3) wineserver Mach port send-right leak check across 20 churn runs
            WINEPREFIX="$port_prefix" WINEMSYNC=1 WINEDEBUG=-all "$WS" -p=30
            WINEPREFIX="$port_prefix" WINEMSYNC=1 WINEDEBUG=-all "$WINE" "$exe" --port-churn >/dev/null
            local ws_pid ports_before ports_after delta
            ws_pid=$(pgrep -n -f "$WS" || true)
            # Identify the persistent wineserver belonging to port_prefix if multiple exist
            for p in $(pgrep -f "wineserver" || true); do
                if lsof -p "$p" 2>/dev/null | grep -q "$port_prefix"; then
                    ws_pid="$p"
                    break
                fi
            done
            if [ -n "$ws_pid" ] && command -v top >/dev/null 2>&1; then
                ports_before=$(top -l 1 -stats pid,ports -pid "$ws_pid" 2>/dev/null | awk -v pid="$ws_pid" '$1==pid{gsub(/[^0-9]/,"",$2); print $2}')
                for _ in $(seq 1 20); do
                    WINEPREFIX="$port_prefix" WINEMSYNC=1 WINEDEBUG=-all "$WINE" "$exe" --port-churn >/dev/null
                done
                ports_after=$(top -l 1 -stats pid,ports -pid "$ws_pid" 2>/dev/null | awk -v pid="$ws_pid" '$1==pid{gsub(/[^0-9]/,"",$2); print $2}')
                WINEPREFIX="$port_prefix" "$WS" -k2 >/dev/null 2>&1 || true
                WINEPREFIX="$port_prefix" "$WS" -w >/dev/null 2>&1 || true
                if [ -n "$ports_before" ] && [ -n "$ports_after" ]; then
                    delta=$((ports_after - ports_before))
                    echo "wineserver Mach ports: before=$ports_before after_20_runs=$ports_after delta=$delta"
                    if [ "$delta" -gt 4 ]; then
                        echo "FAIL: wineserver leaked $delta Mach ports over 20 runs"
                        return 1
                    fi
                fi
            else
                WINEPREFIX="$port_prefix" "$WS" -k2 >/dev/null 2>&1 || true
                WINEPREFIX="$port_prefix" "$WS" -w >/dev/null 2>&1 || true
            fi
        }
        run_case "msync-multi-wait-stress" run_msync_multi_wait_stress
        run_case "proton-ntdll-sync"       bash "$PROJECT_DIR/tests/proton-ntdll-sync-test.sh"
        run_case "steam-appid-unix-env" \
            run_pe "steam-appid-unix-env" "tests/steam-appid-unix-env-test.c" "" "-u SteamGameId -u SteamAppId -u STEAM_COMPAT_APP_ID"
        run_case "ws2_32-sockopt" \
            run_pe "ws2_32-sockopt" "tests/ws2_32-sockopt-test.c" "-lws2_32" ""
        run_case "ws2_32-macos-10045" \
            run_pe "ws2_32-macos-10045" "tests/ws2_32-macos-10045-test.c" "-lws2_32" ""
        run_mft_ffmpeg_transform() {
            local exe="$TMPDIR_PE/mft-ffmpeg-transform.exe"
            local load_log="$TMPDIR_PE/mft-ffmpeg-transform-loaddll.log"
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/tests/media/mft-ffmpeg-transform-test.c" -lole32 -lmfplat -lmfuuid -lm
            WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=+loaddll \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" 2>"$load_log"
            if grep -qi 'winegstreamer\.dll' "$load_log"; then
                echo "FAIL: winegstreamer.dll was loaded during FFmpeg MFT transform test!"
                grep -i 'winegstreamer' "$load_log"
                return 1
            fi
            echo "PASS: zero winegstreamer.dll load verified"
        }
        run_case "mft-ffmpeg-transform" run_mft_ffmpeg_transform
        run_mft_ffmpeg_audio_decoder() {
            local exe="$TMPDIR_PE/mft-ffmpeg-audio-decoder.exe"
            local load_log="$TMPDIR_PE/mft-ffmpeg-audio-decoder-loaddll.log"
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/tests/media/mft-ffmpeg-audio-decoder-test.c" \
                -lole32 -lmfplat -lmfuuid -lmsdmo -lmsacm32 -lwmcodecdspuuid -lstrmiids -ldmoguids -lm
            WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=+loaddll \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" \
                "Z:$PROJECT_DIR/vendor/proton-wine/dlls/mf/tests/aacencdata.bin" \
                "Z:$PROJECT_DIR/vendor/proton-wine/dlls/mf/tests/wmaencdata.bin" \
                "Z:$PROJECT_DIR/vendor/proton-wine/dlls/mf/tests/mp3encdata.bin" 2>"$load_log"
            if grep -qi 'winegstreamer\.dll' "$load_log"; then
                echo "FAIL: winegstreamer.dll was loaded during FFmpeg audio decoder test!"
                grep -i 'winegstreamer' "$load_log"
                return 1
            fi
            echo "PASS: zero winegstreamer.dll load verified"
        }
        run_case "mft-ffmpeg-audio-decoder" run_mft_ffmpeg_audio_decoder
        run_mft_ffmpeg_video_decoder() {
            local exe="$TMPDIR_PE/mft-ffmpeg-video-decoder.exe"
            local load_log="$TMPDIR_PE/mft-ffmpeg-video-decoder-loaddll.log"
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/tests/media/mft-ffmpeg-video-decoder-test.c" \
                -lole32 -lmfplat -lmfuuid -lmsdmo -lwmcodecdspuuid -lstrmiids -ldmoguids -lm
            WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=+loaddll \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" \
                "Z:$PROJECT_DIR/vendor/proton-wine/dlls/mf/tests/h264data.bin" \
                "Z:$PROJECT_DIR/vendor/proton-wine/dlls/mf/tests/wmvencdata.bin" 2>"$load_log"
            if grep -qi 'winegstreamer\.dll' "$load_log"; then
                echo "FAIL: winegstreamer.dll was loaded during FFmpeg video decoder test!"
                grep -i 'winegstreamer' "$load_log"
                return 1
            fi
            echo "PASS: zero winegstreamer.dll load verified"
        }
        run_case "mft-ffmpeg-video-decoder" run_mft_ffmpeg_video_decoder
        run_dshow_ffmpeg() {
            local exe="$TMPDIR_PE/dshow-ffmpeg.exe"
            local load_log="$TMPDIR_PE/dshow-ffmpeg-loaddll.log"
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/tests/media/dshow-ffmpeg-test.c" \
                -lole32 -loleaut32 -lstrmiids -luuid
            WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=+loaddll \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" \
                "Z:$PROJECT_DIR/vendor/proton-wine/dlls/mf/tests/mp3encdata.bin" 2>"$load_log"
            if grep -qi 'winegstreamer\.dll' "$load_log"; then
                echo "FAIL: winegstreamer.dll was loaded during DirectShow FFmpeg test!"
                grep -i 'winegstreamer' "$load_log"
                return 1
            fi
            echo "PASS: zero winegstreamer.dll load verified"
        }
        run_case "dshow-ffmpeg" run_dshow_ffmpeg
        run_winedmo_demuxer() {
            local exe="$TMPDIR_PE/winedmo-demuxer.exe"
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -Wall -Wextra -Werror \
                -isystem "$PROJECT_DIR/vendor/proton-wine/build/include" \
                -isystem "$PROJECT_DIR/vendor/proton-wine/include" \
                -o "$exe" "$PROJECT_DIR/tests/media/winedmo-demuxer-test.c"
            WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=-all \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe"
        }
        run_case "winedmo-demuxer" run_winedmo_demuxer
        run_runtime_media_asan() {
            cmake --preset test -S "$PROJECT_DIR" &&
                cmake --build "$PROJECT_DIR/build/cmake-test" --target flagon-media-tests &&
                ctest --test-dir "$PROJECT_DIR/build/cmake-test" -R '^flagon_media_unit$' --output-on-failure
        }
        run_case "runtime-media-asan" run_runtime_media_asan
        run_case "ws2_32-fd-write-rearm" \
            run_pe "ws2_32-fd-write-rearm" "tests/ws2_32-fd-write-rearm-test.c" "-lws2_32" "WINEMSYNC=1"
        run_case "rawinput-active-window" \
            run_pe "rawinput-active-window" "tests/rawinput-active-window-test.c" "-luser32" "WINEMSYNC=1"
        run_case "macos-window-occlusion" \
            run_pe "macos-window-occlusion" "tests/macos-window-occlusion-test.c" "-ld3d11 -ldxgi -ldxguid -ldwmapi -luser32 -lgdi32" "WINEMSYNC=1"
        run_case "macos-sleep-qos-and-avrt" \
            run_pe "macos-sleep-qos-and-avrt" "tests/macos-sleep-qos-and-avrt-test.c" "-lws2_32" "WINEMSYNC=1"
        run_case "bcrypt-ecdh-rsa" \
            run_pe "bcrypt-ecdh-rsa" "tests/bcrypt-ecdh-rsa-test.c" "-lbcrypt" ""
        run_case "signal-thread-guard" \
            run_pe "signal-thread-guard" "tests/signal-thread-guard-test.c" "" ""
        run_case "rosetta-signal-xstate" \
            run_pe "rosetta-signal-xstate" "tests/rosetta-signal-xstate-test.c" "-mavx2" "ROSETTA_ADVERTISE_AVX=1"
        run_case "rosetta-mach-wpm" \
            run_pe "rosetta-mach-wpm" "tests/rosetta-mach-wpm-test.c" "" ""

        run_vulkan_dpi_swapchain() {
            local exe="$TMPDIR_PE/vulkan-dpi-swapchain.exe"
            local dpi_prefix="$TMPDIR_PE/prefix-dpi"
            local vk_stderr="$TMPDIR_PE/vulkan-dpi-stderr.log"
            mkdir -p "$dpi_prefix"
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/tests/vulkan-dpi-swapchain-test.c"
            WINEPREFIX="$dpi_prefix" WINEDEBUG=-all "$WINE" reg add 'HKCU\Software\Wine\Mac Driver' /v RetinaMode /t REG_SZ /d y /f >/dev/null
            WINEPREFIX="$dpi_prefix" WINEDEBUG=-all "$WINE" reg add 'HKCU\Control Panel\Desktop' /v LogPixels /t REG_DWORD /d 192 /f >/dev/null
            WINEPREFIX="$dpi_prefix" WINEDEBUG=-all "$WS" -k2 >/dev/null 2>&1 || true
            WINEPREFIX="$dpi_prefix" WINEDEBUG=-all "$WS" -w >/dev/null 2>&1 || true
            local rc=0
            # 1) DPI-unaware window: verify 0 VK_SUBOPTIMAL_KHR AND no fshack compute double-blit on macOS.
            WINEPREFIX="$dpi_prefix" WINEDEBUG=warn+vulkan \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" 2>"$vk_stderr" || rc=$?
            if [ "$rc" -eq 0 ] && grep -q "Validation Error:" "$vk_stderr"; then
                echo "FAIL: Vulkan Validation Layer reported errors on DPI-unaware swapchain"
                grep -A 3 "Validation Error:" "$vk_stderr"
                rc=1
            fi
            if [ "$rc" -eq 0 ] && grep -q "Enabled fullscreen hack on swapchain" "$vk_stderr"; then
                echo "FAIL: Vulkan fshack compute double-blit activated on macOS DPI-unaware surface"
                grep "Enabled fullscreen hack" "$vk_stderr"
                rc=1
            elif [ "$rc" -eq 0 ]; then
                echo "PASS: no Vulkan fshack double-blit on macOS DPI-unaware surface"
            fi
            # 2) DPI-aware window: verify full 2x Retina swapchain (1280x720) with 0 VK_SUBOPTIMAL_KHR.
            if [ "$rc" -eq 0 ]; then
                WINEPREFIX="$dpi_prefix" WINEDEBUG=-all \
                    perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" --dpi-aware 2>"$vk_stderr" || rc=$?
                if [ "$rc" -eq 0 ] && grep -q "Validation Error:" "$vk_stderr"; then
                    echo "FAIL: Vulkan Validation Layer reported errors on DPI-aware swapchain"
                    grep -A 3 "Validation Error:" "$vk_stderr"
                    rc=1
                fi
            fi
            WINEPREFIX="$dpi_prefix" "$WS" -k2 >/dev/null 2>&1 || true
            WINEPREFIX="$dpi_prefix" "$WS" -w >/dev/null 2>&1 || true
            return "$rc"
        }
        run_case "vulkan-dpi-swapchain" run_vulkan_dpi_swapchain

        if [ -n "$PE_CC32" ]; then
            run_wow64_cs_recovery() {
                local dll="$TMPDIR_PE/dummy-rosetta.dll"
                local exe="$TMPDIR_PE/wow64-rosetta-cs-recovery.exe"
                "$PE_CC32" "${PE_OPT_FLAGS[@]}" -shared -o "$dll" -xc - <<'EOF'
#include <windows.h>
__declspec(dllexport) int ping(int x) { return x + 1; }
BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, void *r) { (void)h; (void)reason; (void)r; return TRUE; }
EOF
                "$PE_CC32" "${PE_OPT_FLAGS[@]}" -o "$exe" "$PROJECT_DIR/tests/wow64-rosetta-cs-recovery-test.c" -lbcrypt
                WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=-all \
                    perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe" "$dll"
            }
            run_case "wow64-rosetta-cs-recovery" run_wow64_cs_recovery

            run_i386_sse_math_and_stack() {
                local exe="$TMPDIR_PE/i386-sse-math-and-stack-test.exe"
                "$PE_CC32" "${PE_OPT_FLAGS[@]}" -msse2 -o "$exe" "$PROJECT_DIR/tests/i386-sse-math-and-stack-test.c" -lole32
                WINEPREFIX="$TMPDIR_PE/prefix" WINEDEBUG=-all WINEDLLOVERRIDES="d3dx9_43,xaudio2_7=b" \
                    perl -e 'alarm 45; exec @ARGV' "$WINE" "$exe"
            }
            run_case "i386-sse-math-and-stack" run_i386_sse_math_and_stack
        else
            echo "SKIP: 32-bit PE compiler not found; skipping WoW64 CS recovery test"
            SKIP=$((SKIP + 1))
        fi
    else
        echo "SKIP: 64-bit PE compiler not found; skipping standalone PE regression tests"
        SKIP=$((SKIP + 4))
    fi
else
    echo "SKIP: Wine not found at $WINE; skipping Wine-dependent tests"
    SKIP=$((SKIP + 8))
fi

if [ -n "$TMPDIR_SAN" ]; then
    # Stop the PE prefix's wineserver cleanly so LSan runs its exit-time leak check.
    if [ -n "$TMPDIR_PE" ]; then
        WINEPREFIX="$TMPDIR_PE/prefix" "$WS" -k2 >/dev/null 2>&1 || true
        WINEPREFIX="$TMPDIR_PE/prefix" "$WS" -w >/dev/null 2>&1 || true
    fi
    audit_wineserver_sanitizers() {
        local san_fail=0
        local f
        for f in "$TMPDIR_SAN"/wineserver-sanitizer.log*; do
            [ -f "$f" ] || continue
            if grep -qE 'ERROR:|runtime error:|AddressSanitizer:DEADLYSIGNAL|CHECK failed|LeakSanitizer.*fatal error|detect_leaks is not supported' "$f"; then
                echo "FAIL: ASan/UBSan/LSan reported errors in wineserver ($f):"
                cat "$f"
                san_fail=1
            fi
        done
        python3 "$PROJECT_DIR/tests/lib/wineserver-sanitizer.py" --audit "$TMPDIR_SAN" || san_fail=1
        if [ "$san_fail" -eq 0 ]; then
            echo "PASS: wineserver ASan + UBSan + LSan logs clean"
        fi
        return "$san_fail"
    }
    run_case "wineserver-asan-ubsan-lsan-audit" audit_wineserver_sanitizers

    run_wineserver_tsan() {
        local wine_src="$PROJECT_DIR/vendor/proton-wine"
        local tsan_dir="$TMPDIR_SAN/tsan"
        mkdir -p "$tsan_dir/ws-obj" "$tsan_dir/pfx"
        for f in "$wine_src"/server/*.c; do
            local base
            base="$(basename "$f" .c)"
            "$SAN_CC" -arch arm64 -isysroot "$SDK" -std=gnu23 -O1 -g -fno-omit-frame-pointer \
                -fsanitize=thread \
                -c -o "$tsan_dir/ws-obj/${base}.o" "$f" \
                -I"$wine_src/build/server" -I"$wine_src/server" \
                -I"$wine_src/build/include" -I"$wine_src/include" \
                -D__WINESRC__ -DWINE_UNIX_LIB \
                -DBINDIR="\"$WINE_PREFIX_BIN\"" -DDATADIR="\"$FLAGON_WINE_PE/share\"" \
                -fvisibility=hidden -fno-strict-aliasing 2>/dev/null &
        done
        wait
        "$SAN_CC" -arch arm64 -isysroot "$SDK" -fsanitize=thread \
            -o "$tsan_dir/wineserver-tsan" "$tsan_dir/ws-obj"/*.o
        cat > "$tsan_dir/wineserver" <<EOF
#!/bin/sh
export TSAN_OPTIONS="halt_on_error=1:second_deadlock_stack=1:log_path=${tsan_dir}/wineserver-tsan.log"
exec /usr/bin/arch -arm64 /usr/bin/python3 "${PROJECT_DIR}/tests/lib/wineserver-sanitizer.py" "${tsan_dir}/wineserver-tsan" "${tsan_dir}" "\$@"
EOF
        chmod +x "$tsan_dir/wineserver"
        # TSan is a separate runtime. Replace the clone's preferred helper for
        # this stage, and restore the ASan launcher before leaving it.
        cp "$tsan_dir/wineserver" "$FLAGON_WINESERVER" || return 1
        /usr/bin/codesign --force --sign - "$FLAGON_WINESERVER" || return 1
        /usr/bin/codesign --force --sign - "$TMPDIR_SAN/Game.app" || return 1
        local rc=0
        local tsan_pfx="$TMPDIR_PE/prefix"
        if [ -z "$TMPDIR_PE" ] || [ ! -d "$tsan_pfx" ]; then
            tsan_pfx="$tsan_dir/pfx"
        fi
        if [ -n "$TMPDIR_PE" ] && [ -x "$TMPDIR_PE/msync-mixed-wait.exe" ] && [ -x "$TMPDIR_PE/msync-multi-wait-stress.exe" ]; then
            WINEPREFIX="$tsan_pfx" WINESERVER="$tsan_dir/wineserver" WINEMSYNC=1 WINEDEBUG=-all \
                perl -e 'alarm 45; exec @ARGV' "$WINE" "$TMPDIR_PE/msync-mixed-wait.exe" || rc=$?
            if [ "$rc" -eq 0 ]; then
                WINEPREFIX="$tsan_pfx" WINESERVER="$tsan_dir/wineserver" WINEMSYNC=1 WINEDEBUG=-all \
                    perl -e 'alarm 45; exec @ARGV' "$WINE" "$TMPDIR_PE/msync-multi-wait-stress.exe" || rc=$?
            fi
            if [ "$rc" -eq 0 ] && [ -x "$TMPDIR_PE/msync-driver-input.exe" ]; then
                WINEPREFIX="$tsan_pfx" WINESERVER="$tsan_dir/wineserver" WINEMSYNC=1 WINEDEBUG=-all \
                    perl -e 'alarm 45; exec @ARGV' "$WINE" "$TMPDIR_PE/msync-driver-input.exe" || rc=$?
            fi
        fi
        WINEPREFIX="$tsan_pfx" "$tsan_dir/wineserver" -k >/dev/null 2>&1 || true
        WINEPREFIX="$tsan_pfx" "$tsan_dir/wineserver" -w >/dev/null 2>&1 || true
        for f in "$tsan_dir"/wineserver-tsan.log*; do
            [ -f "$f" ] || continue
            if grep -q 'WARNING: ThreadSanitizer:' "$f"; then
                echo "FAIL: ThreadSanitizer reported data race(s) in wineserver ($f):"
                cat "$f"
                rc=1
            fi
        done
        python3 "$PROJECT_DIR/tests/lib/wineserver-sanitizer.py" --audit-tsan "$tsan_dir" || rc=1
        if [ "$rc" -eq 0 ]; then
            echo "PASS: wineserver TSan clean (0 data races across msync mixed-wait + multi-wait stress)"
        fi
        cp "$TMPDIR_SAN/wineserver" "$FLAGON_WINESERVER" || return 1
        /usr/bin/codesign --force --sign - "$FLAGON_WINESERVER" || return 1
        /usr/bin/codesign --force --sign - "$TMPDIR_SAN/Game.app" || return 1
        return "$rc"
    }
    run_case "wineserver-tsan-msync" run_wineserver_tsan

    check_patched_modules_ubsan() {
        local wine_src="$PROJECT_DIR/vendor/proton-wine"
        if [ -n "$PE_CC64" ]; then
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" \
                -c -o "$TMPDIR_SAN/dsoundrender64.o" "$wine_src/dlls/quartz/dsoundrender.c" \
                -I"$wine_src/build/dlls/quartz" -I"$wine_src/dlls/quartz" \
                -I"$wine_src/build/include" -I"$wine_src/include" -I"$wine_src/include/msvcrt" \
                -D_MSVCR_VER=0 -D__WINESRC__ -D__WINE_PE_BUILD
            "$PE_CC64" "${PE_OPT_FLAGS[@]}" \
                -c -o "$TMPDIR_SAN/asfreader64.o" "$wine_src/dlls/qasf/asfreader.c" \
                -I"$wine_src/build/dlls/qasf" -I"$wine_src/dlls/qasf" \
                -I"$wine_src/build/include" -I"$wine_src/include" -I"$wine_src/include/msvcrt" \
                -D_MSVCR_VER=0 -D__WINESRC__ -D__WINE_PE_BUILD
        fi
        "$SAN_CC" -arch x86_64 -isysroot "$SDK" -std=gnu23 -O1 -g -fsanitize=undefined,nullability,local-bounds,float-divide-by-zero \
            -fsanitize-trap=undefined,nullability,local-bounds,float-divide-by-zero \
            -c -o "$TMPDIR_SAN/socket.o" "$wine_src/dlls/ntdll/unix/socket.c" \
            -I"$wine_src/build/dlls/ntdll" -I"$wine_src/dlls/ntdll" \
            -I"$wine_src/build/include" -I"$wine_src/include" \
            -D__WINESRC__ -D_NTSYSTEM_ -D_ACRTIMP= -DWINBASEAPI= -DWINE_UNIX_LIB
        "$SAN_CC" -arch x86_64 -isysroot "$SDK" -std=gnu23 -O1 -g -fsanitize=undefined,nullability,local-bounds,float-divide-by-zero \
            -fsanitize-trap=undefined,nullability,local-bounds,float-divide-by-zero \
            -c -o "$TMPDIR_SAN/cocoa_window.o" "$wine_src/dlls/winemac.drv/cocoa_window.m" \
            -I"$wine_src/build/dlls/winemac.drv" -I"$wine_src/dlls/winemac.drv" \
            -I"$wine_src/build/include" -I"$wine_src/include" \
            -D__WINESRC__ -DWINE_UNIX_LIB
        "$SAN_CC" -arch x86_64 -isysroot "$SDK" -std=gnu23 -O1 -g -fsanitize=undefined,nullability,local-bounds,float-divide-by-zero \
            -fsanitize-trap=undefined,nullability,local-bounds,float-divide-by-zero \
            -c -o "$TMPDIR_SAN/coreaudio.o" "$wine_src/dlls/winecoreaudio.drv/coreaudio.c" \
            -I"$wine_src/build/dlls/winecoreaudio.drv" -I"$wine_src/dlls/winecoreaudio.drv" \
            -I"$wine_src/build/include" -I"$wine_src/include" \
            -D__WINESRC__ -DWINE_UNIX_LIB
        for ms in msync_obj msync_select msync_shm msync_wait; do
            "$SAN_CC" -arch x86_64 -isysroot "$SDK" -std=gnu23 -O1 -g -fsanitize=undefined,nullability,local-bounds,float-divide-by-zero \
                -fsanitize-trap=undefined,nullability,local-bounds,float-divide-by-zero \
                -c -o "$TMPDIR_SAN/${ms}.o" "$wine_src/dlls/ntdll/unix/${ms}.c" \
                -I"$wine_src/build/dlls/ntdll" -I"$wine_src/dlls/ntdll" \
                -I"$wine_src/build/include" -I"$wine_src/include" \
                -D__WINESRC__ -D_NTSYSTEM_ -D_ACRTIMP= -DWINBASEAPI= -DWINE_UNIX_LIB
        done
        echo "PASS: UBSan trap-mode compile clean for dsoundrender, asfreader, socket, cocoa_window, coreaudio, msync"
    }
    run_case "wine-modules-ubsan-compile" check_patched_modules_ubsan
fi

echo ""
echo "================================================================"
echo "Flagon Regression Summary: PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
if [ "$FAIL" -gt 0 ]; then
    echo "Failed: ${FAILED_NAMES[*]}"
    exit 1
fi
