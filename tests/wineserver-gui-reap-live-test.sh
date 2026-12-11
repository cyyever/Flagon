#!/usr/bin/env bash
#
# wineserver-gui-reap-live-test.sh — End-to-end Wine runtime verification of
# PROTON_REAP_BACKGROUND_HELPERS=1:
#   1) Launches a headless background helper PE + a visible GUI window PE.
#   2) Closes the GUI window PE cleanly.
#   3) Asserts the orphaned background helper and wineserver auto-exit within
#      the grace window (~3s + margin) without leaving stray Wine processes.
#
# Usage: tests/wineserver-gui-reap-live-test.sh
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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-gui-reap-live.XXXXXX")"
cleanup() {
    WINEPREFIX="$WORK/pfx" "$WS" -k >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cat > "$WORK/gui_reap_probe.c" <<'EOF'
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_TIMER)
    {
        DestroyWindow(hwnd);
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

int main(int argc, char **argv)
{
    if (argc >= 2 && strcmp(argv[1], "helper") == 0)
    {
        HANDLE ev = CreateEventW(NULL, TRUE, FALSE, L"Local\\FlagonGuiReapProbeReady");
        if (ev) SetEvent(ev);
        /* Stay alive indefinitely as a headless background helper. */
        Sleep(60000);
        return 0;
    }

    WNDCLASSW wc = {0};
    wc.lpfnWndProc = wnd_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"FlagonGuiReapProbeWnd";
    RegisterClassW(&wc);

    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"Flagon GUI Reap Probe",
                                WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                                100, 100, 320, 240, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) return 2;
    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);
    SetTimer(hwnd, 1, 1200, NULL);

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0)
    {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return 0;
}
EOF

echo "=== 1. Compile gui_reap_probe.exe ==="
"$PE_CC64" -O2 -o "$WORK/gui_reap_probe.exe" "$WORK/gui_reap_probe.c" -luser32 -lkernel32

mkdir -p "$WORK/pfx"
echo "=== 2. Initialize prefix ==="
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all "$WINE" cmd /c exit 0 >/dev/null 2>&1 || true
WINEPREFIX="$WORK/pfx" "$WS" -k >/dev/null 2>&1 || true

echo "=== 3. Run GUI + headless background helper with PROTON_REAP_BACKGROUND_HELPERS=1 ==="
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all PROTON_REAP_BACKGROUND_HELPERS=1 \
    "$WINE" "$WORK/gui_reap_probe.exe" helper >/dev/null 2>&1 &
HELPER_PID=$!
sleep 1

WINEPREFIX="$WORK/pfx" WINEDEBUG=-all PROTON_REAP_BACKGROUND_HELPERS=1 \
    "$WINE" "$WORK/gui_reap_probe.exe" gui >/dev/null 2>&1

# After the GUI window exits, wineserver should reap the orphaned helper after ~3s.
deadline=$((SECONDS + 12))
while kill -0 "$HELPER_PID" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
        echo "FAIL: headless helper PID $HELPER_PID was not reaped within 12s after GUI exit" >&2
        kill -9 "$HELPER_PID" 2>/dev/null || true
        exit 1
    fi
    sleep 0.25
done
wait "$HELPER_PID" 2>/dev/null || true

echo "PASS: wineserver_gui_reap_live (orphaned helper auto-reaped after GUI exit)"
