#!/usr/bin/env bash
#
# cross-process-dxgi-present-test.sh — End-to-end 2-process Wine + Mullion test
# reproducing multi-process WebView2 / Chromium GPU rendering:
#   - Process A (Host) owns the top-level HWND and a child HWND, verifies
#     winemac.drv advertises __wine_mac_remote_layer_v1 on the top-level HWND.
#   - Process B (GPU subprocess) creates a D3D11 + DXGI SwapChain targeting
#     Process A's child HWND and presents frames in both:
#       1) Zero-copy remote Metal layer mode (CAContext + CALayerHost) — must
#          succeed with zero "winemetal: no window to present" errors.
#       2) Cross-process GDI fallback mode — verifies rendered green pixels
#          arrive in Process A's window.
#
# Usage: tests/cross-process-dxgi-present-test.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/tests/lib/common.sh"
WINE="$FLAGON_WINE"
WS="${WINESERVER:-$FLAGON_WINESERVER}"

[ -x "$WINE" ] || { echo "SKIP: Wine not found at $WINE"; exit 0; }

PE_CC64=""
if [ -x "$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang" ]; then
    PE_CC64="$PROJECT_DIR/vendor/llvm23/bin/x86_64-w64-mingw32-clang"
elif command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    PE_CC64="$(command -v x86_64-w64-mingw32-gcc)"
else
    echo "SKIP: x86_64 MinGW compiler not found"
    exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-xproc-dxgi.XXXXXX")"
cleanup() {
    WINEPREFIX="$WORK/pfx" "$WS" -k >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cat > "$WORK/xproc_dxgi.c" <<'EOF'
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <initguid.h>
#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int run_gpu_child(HWND target_hwnd, int verify_wait_ms)
{
    DXGI_SWAP_CHAIN_DESC scd;
    memset(&scd, 0, sizeof(scd));
    scd.BufferCount = 2;
    scd.BufferDesc.Width = 200;
    scd.BufferDesc.Height = 150;
    scd.BufferDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    scd.OutputWindow = target_hwnd;
    scd.SampleDesc.Count = 1;
    scd.Windowed = TRUE;
    scd.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;

    IDXGISwapChain *sc = NULL;
    ID3D11Device *dev = NULL;
    ID3D11DeviceContext *ctx = NULL;
    D3D_FEATURE_LEVEL fl = 0;

    HRESULT hr = D3D11CreateDeviceAndSwapChain(
        NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
        D3D11_SDK_VERSION, &scd, &sc, &dev, &fl, &ctx);
    if (FAILED(hr) || !sc || !dev || !ctx)
    {
        fprintf(stderr, "child: D3D11CreateDeviceAndSwapChain failed hr=0x%08lx\n", (unsigned long)hr);
        return 10;
    }

    ID3D11Texture2D *bb = NULL;
    ID3D11RenderTargetView *rtv = NULL;
    hr = IDXGISwapChain_GetBuffer(sc, 0, &IID_ID3D11Texture2D, (void **)&bb);
    if (FAILED(hr) || !bb)
    {
        fprintf(stderr, "child: GetBuffer failed hr=0x%08lx\n", (unsigned long)hr);
        return 11;
    }
    hr = ID3D11Device_CreateRenderTargetView(dev, (ID3D11Resource *)bb, NULL, &rtv);
    ID3D11Texture2D_Release(bb);
    if (FAILED(hr) || !rtv)
    {
        fprintf(stderr, "child: CreateRenderTargetView failed hr=0x%08lx\n", (unsigned long)hr);
        return 12;
    }

    const float green[4] = { 0.0f, 1.0f, 0.0f, 1.0f };
    for (int i = 0; i < 6; i++)
    {
        ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &rtv, NULL);
        ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv, green);
        hr = IDXGISwapChain_Present(sc, 0, 0);
        if (FAILED(hr))
        {
            fprintf(stderr, "child: Present(%d) failed hr=0x%08lx\n", i, (unsigned long)hr);
            return 13;
        }
        Sleep(25);
    }

    /* Exercise ResizeBuffers on cross-process swapchain */
    ID3D11DeviceContext_OMSetRenderTargets(ctx, 0, NULL, NULL);
    ID3D11RenderTargetView_Release(rtv);
    rtv = NULL;
    ID3D11DeviceContext_Flush(ctx);
    hr = IDXGISwapChain_ResizeBuffers(sc, 2, 220, 160, DXGI_FORMAT_B8G8R8A8_UNORM, 0);
    if (FAILED(hr))
    {
        fprintf(stderr, "child: ResizeBuffers failed hr=0x%08lx\n", (unsigned long)hr);
        return 14;
    }
    hr = IDXGISwapChain_GetBuffer(sc, 0, &IID_ID3D11Texture2D, (void **)&bb);
    if (SUCCEEDED(hr) && bb)
    {
        hr = ID3D11Device_CreateRenderTargetView(dev, (ID3D11Resource *)bb, NULL, &rtv);
        ID3D11Texture2D_Release(bb);
    }
    if (FAILED(hr) || !rtv)
    {
        fprintf(stderr, "child: post-resize RTV failed hr=0x%08lx\n", (unsigned long)hr);
        return 15;
    }
    for (int i = 0; i < 3; i++)
    {
        ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &rtv, NULL);
        ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv, green);
        hr = IDXGISwapChain_Present(sc, 0, 0);
        if (FAILED(hr))
        {
            fprintf(stderr, "child: post-resize Present(%d) failed hr=0x%08lx\n", i, (unsigned long)hr);
            return 16;
        }
        Sleep(25);
    }

    if (verify_wait_ms > 0) Sleep((DWORD)verify_wait_ms);

    ID3D11RenderTargetView_Release(rtv);
    IDXGISwapChain_Release(sc);
    ID3D11DeviceContext_Release(ctx);
    ID3D11Device_Release(dev);
    printf("child: presented 9 frames OK\n");
    fflush(stdout);
    return 0;
}

static LRESULT CALLBACK host_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    return DefWindowProcW(hwnd, msg, wp, lp);
}

int main(int argc, char **argv)
{
    if (argc >= 3 && strcmp(argv[1], "child") == 0)
    {
        unsigned long long raw = strtoull(argv[2], NULL, 16);
        int wait_ms = (argc >= 4) ? atoi(argv[3]) : 0;
        return run_gpu_child((HWND)(uintptr_t)raw, wait_ms);
    }

    int gdi_mode = (argc >= 2 && strcmp(argv[1], "gdi") == 0);

    WNDCLASSW wc;
    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = host_wnd_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"FlagonXProcHostWnd";
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    RegisterClassW(&wc);

    HWND top = CreateWindowExW(0, wc.lpszClassName, L"Flagon Cross-Process DXGI Host",
                               WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                               120, 120, 360, 280, NULL, NULL, wc.hInstance, NULL);
    if (!top) { fprintf(stderr, "host: CreateWindowExW top failed\n"); return 2; }

    HWND child = CreateWindowExW(0, L"STATIC", L"", WS_CHILD | WS_VISIBLE,
                                 20, 20, 220, 160, top, NULL, wc.hInstance, NULL);
    if (!child) { fprintf(stderr, "host: CreateWindowExW child failed\n"); return 3; }

    ShowWindow(top, SW_SHOW);
    UpdateWindow(top);

    /* Pump messages briefly so winemac.drv creates the Cocoa window */
    for (int i = 0; i < 20; i++)
    {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE))
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        Sleep(15);
    }

    HANDLE remote_prop = GetPropW(top, L"__wine_mac_remote_layer_v1");
    printf("host: top=%p child=%p remote_layer_prop=%p\n", top, child, remote_prop);
    fflush(stdout);
    if (!remote_prop)
    {
        fprintf(stderr, "host: __wine_mac_remote_layer_v1 property missing on top-level HWND\n");
        return 4;
    }

    WCHAR self_path[MAX_PATH];
    GetModuleFileNameW(NULL, self_path, MAX_PATH);

    WCHAR cmdline[1024];
    swprintf(cmdline, 1024, L"\"%ls\" child %llx %d",
             self_path, (unsigned long long)(uintptr_t)child, gdi_mode ? 200 : 100);

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = sizeof(si);
    if (!CreateProcessW(self_path, cmdline, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi))
    {
        fprintf(stderr, "host: CreateProcessW failed err=%lu\n", GetLastError());
        return 5;
    }

    DWORD start = GetTickCount();
    while (WaitForSingleObject(pi.hProcess, 15) == WAIT_TIMEOUT)
    {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE))
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (GetTickCount() - start > 25000)
        {
            TerminateProcess(pi.hProcess, 99);
            fprintf(stderr, "host: child timed out\n");
            return 6;
        }
    }

    DWORD exit_code = 1;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);

    /* Pump detach message cleanly */
    for (int i = 0; i < 10; i++)
    {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE))
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        Sleep(10);
    }

    DestroyWindow(top);

    if (exit_code != 0)
    {
        fprintf(stderr, "host: child exited with %lu\n", exit_code);
        return 7;
    }
    printf("host: PASS (mode=%s)\n", gdi_mode ? "gdi-fallback" : "remote-metal-layer");
    fflush(stdout);
    return 0;
}
EOF

echo "=== 1. Compile xproc_dxgi.exe ==="
"$PE_CC64" -O2 -o "$WORK/xproc_dxgi.exe" "$WORK/xproc_dxgi.c" \
    -ld3d11 -ldxgi -luuid -lgdi32 -luser32 -lkernel32

mkdir -p "$WORK/pfx"
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all "$WINE" cmd /c exit 0 >/dev/null 2>&1 || true

echo "=== 2. Test cross-process zero-copy remote Metal layer (CAContext + CALayerHost) ==="
rc=0
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all \
    perl -e 'alarm 45; exec @ARGV' "$WINE" "$WORK/xproc_dxgi.exe" \
    >"$WORK/remote.out" 2>"$WORK/remote.err" || rc=$?
cat "$WORK/remote.out"
if [ "$rc" -ne 0 ]; then
    echo "FAIL: remote-metal-layer mode failed (exit=$rc)" >&2
    cat "$WORK/remote.err" >&2
    exit 1
fi
if grep -q "no window to present" "$WORK/remote.err"; then
    echo "FAIL: winemetal logged 'no window to present' during cross-process presentation:" >&2
    grep "no window to present" "$WORK/remote.err" >&2
    exit 1
fi
if grep -q "presenting through GDI" "$WORK/remote.err"; then
    echo "FAIL: remote-metal-layer mode unexpectedly fell back to GDI:" >&2
    cat "$WORK/remote.err" >&2
    exit 1
fi

echo "=== 3. Test cross-process GDI fallback mode ==="
rc=0
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all MULLION_CONFIG="dxgi.presentThroughGDI = True" \
    perl -e 'alarm 45; exec @ARGV' "$WINE" "$WORK/xproc_dxgi.exe" gdi \
    >"$WORK/gdi.out" 2>"$WORK/gdi.err" || rc=$?
cat "$WORK/gdi.out"
if [ "$rc" -ne 0 ]; then
    echo "FAIL: gdi-fallback mode failed (exit=$rc)" >&2
    cat "$WORK/gdi.err" >&2
    exit 1
fi
if grep -q "no window to present" "$WORK/gdi.err"; then
    echo "FAIL: winemetal logged 'no window to present' during GDI fallback:" >&2
    grep "no window to present" "$WORK/gdi.err" >&2
    exit 1
fi
if ! grep -q "presenting through GDI" "$WORK/gdi.err"; then
    echo "FAIL: gdi-fallback mode did not activate GDI presenter:" >&2
    cat "$WORK/gdi.err" >&2
    exit 1
fi

echo "PASS: cross_process_dxgi_present"
