#!/usr/bin/env bash
#
# winemac-cross-process-cursor-test.sh — Verify a cursor set by another process
# sharing a window's thread input is shown by winemac.drv. Embedded browser
# processes (Edge WebView2, CEF) set cursors for windows owned by the host
# process; cursor handles are per-process, so the host must rebuild them from
# the image the owner published to wineserver.
#
#   1) Parent creates a topmost window without a class cursor and moves the
#      mouse over it.
#   2) Child attaches to the parent's thread input and sets a custom cursor,
#      then the system hand cursor.
#   3) The parent's winemac trace must show both cursors rebuilt locally: the
#      custom one as image frames, the hand one as the native Cocoa cursor.
#
# Moves the mouse pointer briefly and restores it afterwards.
#
# Usage: tests/winemac-cross-process-cursor-test.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/tests/lib/common.sh"
WINE="$FLAGON_WINE"
WS="${WINESERVER:-$FLAGON_WINESERVER}"

[ -x "$WINE" ] || { echo "SKIP: Wine not found at $WINE"; exit 0; }
TOOLCHAIN="$(flagon_llvm_mingw_dir)" || { echo "SKIP: MinGW toolchain not built"; exit 0; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-cursor.XXXXXX")"
cleanup() {
    WINEPREFIX="$WORK/pfx" "$WS" -k >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cat > "$WORK/cursor_probe.c" <<'EOF'
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void pump(DWORD ms)
{
    DWORD end = GetTickCount() + ms;
    MSG msg;
    for (;;)
    {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        if ((LONG)(end - GetTickCount()) <= 0) return;
        MsgWaitForMultipleObjects(0, NULL, FALSE, end - GetTickCount(), QS_ALLINPUT);
    }
}

static int child(DWORD parent_tid)
{
    BYTE and_mask[32 * 4], xor_mask[32 * 4];
    HCURSOR custom, hand;

    if (!AttachThreadInput(GetCurrentThreadId(), parent_tid, TRUE))
    {
        printf("child: AttachThreadInput failed %lu\n", GetLastError());
        return 2;
    }
    memset(and_mask, 0xff, sizeof(and_mask));
    memset(xor_mask, 0, sizeof(xor_mask));
    for (int y = 8; y < 24; y++) { and_mask[y * 4 + 1] = 0; and_mask[y * 4 + 2] = 0; }
    custom = CreateCursor(GetModuleHandleW(NULL), 4, 5, 32, 32, and_mask, xor_mask);
    hand = LoadCursorW(NULL, (const WCHAR *)IDC_HAND);
    if (!custom || !hand) { printf("child: cursor creation failed\n"); return 3; }
    printf("child: custom %p hand %p\n", custom, hand);
    fflush(stdout);

    SetCursor(custom);
    Sleep(800);
    SetCursor(hand);
    Sleep(800);
    SetCursor(NULL);
    DestroyCursor(custom);
    return 0;
}

int main(int argc, char **argv)
{
    WCHAR cmdline[MAX_PATH + 64], path[MAX_PATH];
    PROCESS_INFORMATION pi;
    STARTUPINFOW si = { sizeof(si) };
    WNDCLASSW wc = {0};
    POINT saved;
    DWORD exit_code = 1;
    HWND hwnd;

    if (argc == 3 && !strcmp(argv[1], "child")) return child(strtoul(argv[2], NULL, 10));

    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"FlagonCrossProcessCursor";
    RegisterClassW(&wc);
    hwnd = CreateWindowExW(WS_EX_TOPMOST, wc.lpszClassName, L"Flagon Cross-Process Cursor",
                           WS_POPUP | WS_VISIBLE, 200, 200, 320, 320, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) { printf("parent: CreateWindowExW failed\n"); return 1; }
    SetForegroundWindow(hwnd);
    pump(300);
    GetCursorPos(&saved);
    SetCursorPos(360, 360);
    pump(300);

    GetModuleFileNameW(NULL, path, MAX_PATH);
    _snwprintf(cmdline, sizeof(cmdline) / sizeof(cmdline[0]), L"\"%s\" child %lu", path, GetCurrentThreadId());
    if (!CreateProcessW(path, cmdline, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi))
    {
        printf("parent: CreateProcessW failed %lu\n", GetLastError());
        return 1;
    }
    printf("parent: pid %04lx window %p\n", GetCurrentProcessId(), hwnd);
    fflush(stdout);
    for (DWORD start = GetTickCount(); GetTickCount() - start < 15000;)
    {
        if (MsgWaitForMultipleObjects(1, &pi.hProcess, FALSE, 100, QS_ALLINPUT) == WAIT_OBJECT_0) break;
        pump(0);
    }
    pump(200);
    GetExitCodeProcess(pi.hProcess, &exit_code);
    SetCursorPos(saved.x, saved.y);
    DestroyWindow(hwnd);
    printf("parent: child exit %lu\n", exit_code);
    return exit_code;
}
EOF

echo "=== 1. Compile cursor_probe.exe ==="
"$TOOLCHAIN/x86_64-w64-mingw32-clang" -O2 -o "$WORK/cursor_probe.exe" "$WORK/cursor_probe.c" -luser32

mkdir -p "$WORK/pfx"
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all "$WINE" cmd /c exit 0 >/dev/null 2>&1 || true

echo "=== 2. Run cross-process cursor probe ==="
rc=0
WINEPREFIX="$WORK/pfx" WINEDEBUG=+cursor,+pid \
    perl -e 'alarm 60; exec @ARGV' "$WINE" "$WORK/cursor_probe.exe" \
    >"$WORK/probe.out" 2>"$WORK/probe.err" || rc=$?
tr -d '\r' <"$WORK/probe.out"
[ "$rc" -eq 0 ] || { echo "FAIL: cursor_probe exited $rc" >&2; tail -40 "$WORK/probe.err" >&2; exit 1; }

parent_pid="$(tr -d '\r' <"$WORK/probe.out" | sed -n 's/^parent: pid \([0-9a-f]*\).*/\1/p')"
[ -n "$parent_pid" ] || { echo "FAIL: parent pid not reported" >&2; exit 1; }
grep "^$parent_pid:" "$WORK/probe.err" >"$WORK/parent.trace" || true

fail() { echo "FAIL: $1" >&2; grep -i "setcursor\|cursor" "$WORK/parent.trace" | tail -30 >&2; exit 1; }
local_count="$(grep -c "using local cursor .* from other process" "$WORK/parent.trace" || true)"
[ "$local_count" -ge 2 ] || fail "parent did not rebuild both foreign cursors (got $local_count)"
grep -q "GetIconInfoExW failed" "$WORK/parent.trace" && fail "winemac could not read a cursor"
grep -q "setting cursor with cursor_name (null) cursor_frames 0x" "$WORK/parent.trace" \
    || fail "custom cursor image was not shown"
grep -q 'setting cursor with cursor_name .*pointingHandCursor' "$WORK/parent.trace" \
    || fail "system hand cursor was not mapped to the native Cocoa cursor"

echo "PASS: winemac_cross_process_cursor"
