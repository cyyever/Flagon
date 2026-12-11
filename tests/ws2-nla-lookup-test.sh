#!/usr/bin/env bash
#
# ws2-nla-lookup-test.sh — Verify ws2_32 reports a connected network through
# WSALookupServiceBeginW/NextW(NS_NLA). Chromium-based clients (Edge WebView2,
# CEF) treat an empty NLA enumeration as "offline" and set navigator.onLine to
# false, which makes launchers such as Epic Games Launcher show offline mode.
#
# Usage: tests/ws2-nla-lookup-test.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/tests/lib/common.sh"
WINE="$FLAGON_WINE"
WS="${WINESERVER:-$FLAGON_WINESERVER}"

[ -x "$WINE" ] || { echo "SKIP: Wine not found at $WINE"; exit 0; }
if ! ifconfig -lu | tr ' ' '\n' | grep -vq '^lo'; then
    echo "SKIP: no non-loopback network interface is up"
    exit 0
fi

TOOLCHAIN="$(flagon_llvm_mingw_dir)" || { echo "SKIP: MinGW toolchain not built"; exit 0; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/flagon-nla-lookup.XXXXXX")"
cleanup() {
    WINEPREFIX="$WORK/pfx" "$WS" -k >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cat > "$WORK/nla_probe.c" <<'EOF'
#include <winsock2.h>
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, ...) do { if (!(cond)) { printf("FAIL: " __VA_ARGS__); printf("\n"); return 1; } } while (0)

static int lookup_nla(void)
{
    union { WSAQUERYSETW set; char buffer[4096]; } results;
    WSAQUERYSETW query;
    HANDLE lookup;
    DWORD len;
    int ret;

    memset(&query, 0, sizeof(query));
    query.dwSize = sizeof(query);
    query.dwNameSpace = NS_NLA;
    /* The calls Chromium's NetworkChangeNotifierWin makes. */
    ret = WSALookupServiceBeginW(&query, LUP_RETURN_ALL, &lookup);
    CHECK(ret == 0, "NLA begin returned %d error %d", ret, WSAGetLastError());

    len = 0;
    ret = WSALookupServiceNextW(lookup, LUP_RETURN_NAME, &len, NULL);
    CHECK(ret == SOCKET_ERROR && WSAGetLastError() == WSAEFAULT,
          "sizing next returned %d error %d", ret, WSAGetLastError());
    CHECK(len > sizeof(WSAQUERYSETW) && len <= sizeof(results), "required length %lu", len);

    len = sizeof(results);
    ret = WSALookupServiceNextW(lookup, LUP_RETURN_NAME, &len, &results.set);
    CHECK(ret == 0, "next returned %d error %d", ret, WSAGetLastError());
    CHECK(results.set.dwNameSpace == NS_NLA, "namespace %lu", results.set.dwNameSpace);
    CHECK(results.set.lpszServiceInstanceName && results.set.lpszServiceInstanceName[0],
          "missing network name");

    len = sizeof(results);
    ret = WSALookupServiceNextW(lookup, LUP_RETURN_NAME, &len, &results.set);
    CHECK(ret == SOCKET_ERROR && WSAGetLastError() == WSA_E_NO_MORE,
          "second next returned %d error %d", ret, WSAGetLastError());

    CHECK(WSALookupServiceEnd(lookup) == 0, "NLA end failed");
    printf("nla: connected network reported\n");
    return 0;
}

static int lookup_other_namespace(void)
{
    union { WSAQUERYSETW set; char buffer[4096]; } results;
    WSAQUERYSETW query;
    HANDLE lookup;
    DWORD len = sizeof(results);
    int ret;

    memset(&query, 0, sizeof(query));
    query.dwSize = sizeof(query);
    query.dwNameSpace = NS_DNS;
    ret = WSALookupServiceBeginW(&query, LUP_RETURN_NAME, &lookup);
    CHECK(ret == 0, "DNS begin returned %d error %d", ret, WSAGetLastError());
    ret = WSALookupServiceNextW(lookup, LUP_RETURN_NAME, &len, &results.set);
    CHECK(ret == SOCKET_ERROR && WSAGetLastError() == WSA_E_NO_MORE,
          "DNS next returned %d error %d", ret, WSAGetLastError());
    CHECK(WSALookupServiceEnd(lookup) == 0, "DNS end failed");
    return 0;
}

int main(void)
{
    WSADATA data;
    int ret;

    if (WSAStartup(MAKEWORD(2, 2), &data)) { printf("FAIL: WSAStartup\n"); return 1; }
    ret = lookup_nla() || lookup_other_namespace();
    WSACleanup();
    if (!ret) printf("PASS\n");
    return ret;
}
EOF

mkdir -p "$WORK/pfx"
WINEPREFIX="$WORK/pfx" WINEDEBUG=-all "$WINE" cmd /c exit 0 >/dev/null 2>&1 || true

for arch in x86_64 i686; do
    echo "=== $arch ==="
    "$TOOLCHAIN/$arch-w64-mingw32-clang" -O2 -o "$WORK/nla_probe_$arch.exe" "$WORK/nla_probe.c" -lws2_32
    out="$(WINEPREFIX="$WORK/pfx" WINEDEBUG=-all \
        perl -e 'alarm 60; exec @ARGV' "$WINE" "$WORK/nla_probe_$arch.exe" 2>&1 | tr -d '\r')" || true
    echo "$out"
    grep -qx PASS <<<"$out" || { echo "FAIL: ws2_nla_lookup ($arch)" >&2; exit 1; }
done

echo "PASS: ws2_nla_lookup"
