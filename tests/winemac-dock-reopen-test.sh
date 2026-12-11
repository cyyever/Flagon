#!/usr/bin/env bash
#
# winemac-dock-reopen-test.sh — End-to-end Wine test for winemac.drv + explorer
# Dock-icon reopen of tray-hidden (SW_HIDE) Windows applications:
#   1) Registers a system tray icon with Shell_NotifyIconW (NIM_ADD) + callback.
#   2) Hides its window (SW_HIDE).
#   3) Sends registered "WineMacTrayReopen" to Shell_TrayWnd with its own PID
#      (the exact message macdrv_app_reopen_requested() emits on Dock click).
#   4) Verifies the owner window receives WM_LBUTTONDBLCLK + WM_LBUTTONUP on
#      its tray callback message.
#
# Usage: tests/winemac-dock-reopen-test.sh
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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-dock-reopen.XXXXXX")"
cleanup() {
    WINEPREFIX="$WORK/pfx" "$WS" -k >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cat > "$WORK/dock_reopen_probe.c" <<'EOF'
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <string.h>

#define WM_TEST_TRAY (WM_APP + 42)

static int g_got_dblclk = 0;
static int g_got_lbuttonup = 0;

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_TEST_TRAY)
    {
        UINT ev = LOWORD(lp);
        if (ev == WM_LBUTTONDBLCLK) g_got_dblclk = 1;
        if (ev == WM_LBUTTONUP) g_got_lbuttonup = 1;
        if (g_got_dblclk && g_got_lbuttonup)
            PostQuitMessage(0);
        return 0;
    }
    if (msg == WM_TIMER)
    {
        PostQuitMessage(2);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

int main(void)
{
    WNDCLASSW wc;
    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = wnd_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"FlagonDockReopenProbe";
    RegisterClassW(&wc);

    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"Flagon Dock Reopen Probe",
                                WS_OVERLAPPEDWINDOW, 100, 100, 240, 180,
                                NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) { fprintf(stderr, "CreateWindowExW failed\n"); return 1; }

    NOTIFYICONDATAW nid;
    memset(&nid, 0, sizeof(nid));
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = 7;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = WM_TEST_TRAY;
    nid.hIcon = LoadIconW(NULL, MAKEINTRESOURCEW(32512));
    wcscpy(nid.szTip, L"Flagon Dock Reopen Test");

    if (!Shell_NotifyIconW(NIM_ADD, &nid))
    {
        fprintf(stderr, "Shell_NotifyIconW(NIM_ADD) failed\n");
        return 2;
    }

    ShowWindow(hwnd, SW_HIDE);

    /* Locate explorer's Shell_TrayWnd (wait briefly for explorer startup) */
    HWND tray = NULL;
    for (int i = 0; i < 40 && !tray; i++)
    {
        tray = FindWindowW(L"Shell_TrayWnd", NULL);
        if (!tray) Sleep(50);
    }
    if (!tray)
    {
        fprintf(stderr, "Shell_TrayWnd not found\n");
        Shell_NotifyIconW(NIM_DELETE, &nid);
        return 3;
    }

    UINT reopen_msg = RegisterWindowMessageW(L"WineMacTrayReopen");
    SendNotifyMessageW(tray, reopen_msg, (WPARAM)GetCurrentProcessId(), 0);

    SetTimer(hwnd, 1, 5000, NULL);
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0)
    {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    Shell_NotifyIconW(NIM_DELETE, &nid);
    DestroyWindow(hwnd);

    printf("dock_reopen: dblclk=%d lbuttonup=%d\n", g_got_dblclk, g_got_lbuttonup);
    fflush(stdout);
    return (g_got_dblclk && g_got_lbuttonup) ? 0 : 4;
}
EOF

echo "=== 1. Compile dock_reopen_probe.exe ==="
"$PE_CC64" -O2 -o "$WORK/dock_reopen_probe.exe" "$WORK/dock_reopen_probe.c" \
    -lshell32 -luser32 -lkernel32

mkdir -p "$WORK/pfx"
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all "$WINE" cmd /c exit 0 >/dev/null 2>&1 || true

echo "=== 2. Run Dock-to-Tray reopen test ==="
rc=0
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all \
    perl -e 'alarm 30; exec @ARGV' "$WINE" "$WORK/dock_reopen_probe.exe" \
    >"$WORK/reopen.out" 2>"$WORK/reopen.err" || rc=$?
cat "$WORK/reopen.out"
if [ "$rc" -ne 0 ]; then
    echo "FAIL: dock_reopen_probe failed (exit=$rc)" >&2
    cat "$WORK/reopen.err" >&2
    exit 1
fi

echo "PASS: winemac_dock_reopen"
