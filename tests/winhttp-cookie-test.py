#!/usr/bin/env python3
"""Run Wine's cookie parser and cache with allocation accounting and sanitizers."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile


PREAMBLE = r'''
#include <assert.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "wine/list.h"
typedef int BOOL;
typedef unsigned int DWORD;
typedef wchar_t WCHAR;
#define TRUE 1
#define FALSE 0
#define ERROR_SUCCESS 0
#define ERROR_OUTOFMEMORY 14
#define WINHTTP_ADDREQ_FLAG_ADD 0x20000000
#define WINHTTP_ADDREQ_FLAG_COALESCE_WITH_SEMICOLON 0x01000000
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define TRACE(...) ((void)0)
#define FIXME(...) ((void)0)
#define lstrlenW wcslen
#define lstrcpyW wcscpy
#define wcsicmp wcscasecmp
#define EnterCriticalSection(cs) ((void)(cs))
#define LeaveCriticalSection(cs) ((void)(cs))
struct session { struct list cookie_cache; int cs; };
struct connect { struct session *session; WCHAR *servername; };
struct request { struct connect *connect; WCHAR *path; };
static WCHAR header[256];
static DWORD add_request_headers(struct request *request, const WCHAR *text, DWORD len, DWORD flags)
{
    (void)request;
    assert(flags == (WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_COALESCE_WITH_SEMICOLON));
    assert(len < ARRAY_SIZE(header));
    memcpy(header, text, len * sizeof(WCHAR));
    header[len] = 0;
    return ERROR_SUCCESS;
}
static size_t live_allocations;
static void *tracked_malloc(size_t size)
{
    void *result = malloc(size);
    if (result) ++live_allocations;
    return result;
}
static void *tracked_calloc(size_t count, size_t size)
{
    void *result = calloc(count, size);
    if (result) ++live_allocations;
    return result;
}
static WCHAR *tracked_wcsdup(const WCHAR *text)
{
    size_t size = (wcslen(text) + 1) * sizeof(WCHAR);
    WCHAR *result = tracked_malloc(size);
    if (result) memcpy(result, text, size);
    return result;
}
static void tracked_free(void *pointer)
{
    if (!pointer) return;
    assert(live_allocations);
    --live_allocations;
    free(pointer);
}
#define malloc tracked_malloc
#define calloc tracked_calloc
#define wcsdup tracked_wcsdup
#define free tracked_free
'''

PROBE = r'''
int main(void)
{
    static const WCHAR *cases[] = {
        L"name=value",
        L"name=value; Domain=example.org; Path=/dir/file",
        L"name=value; Domain=unused.invalid; Domain=example.org; Path=/other/file; Path=/dir/file",
        L"name=value; Domain; Path",
        L"name=value; Domain=unused.invalid; Domain; Path=/other/file; Path",
        L"name=value; HttpOnly; Domain=example.org; Secure; Path=/dir/file"
    };
    unsigned int failed = 0;
    for (unsigned int i = 0; i < ARRAY_SIZE(cases); ++i)
    {
        size_t before = live_allocations;
        struct session session;
        struct connect connect = {&session, L"example.org"};
        struct request request = {&connect, L"/dir/page"};
        list_init(&session.cookie_cache);
        for (unsigned int repeat = 0; repeat < 32; ++repeat)
        {
            assert(set_cookies(&request, cases[i]));
            assert(list_count(&session.cookie_cache) == 1);
            struct domain *domain = LIST_ENTRY(list_head(&session.cookie_cache), struct domain, entry);
            assert(!wcscmp(domain->name, L"example.org"));
            assert(list_count(&domain->cookies) == 1);
            struct cookie *cookie = LIST_ENTRY(list_head(&domain->cookies), struct cookie, entry);
            assert(!wcscmp(cookie->path, L"/dir"));
            header[0] = 0;
            assert(add_cookie_headers(&request) == ERROR_SUCCESS);
            assert(!wcscmp(header, L"Cookie: name=value"));
        }
        destroy_cookies(&session);
        assert(list_empty(&session.cookie_cache));
        if (live_allocations != before)
        {
            fprintf(stderr, "FAIL cookie case %u leaked %zu allocations after 32 updates\n",
                    i, live_allocations - before);
            ++failed;
        }
    }
    if (failed) return 1;
    puts("PASS cookie replacement, duplicate/valueless attributes, header semantics and complete cleanup");
    return 0;
}
'''


def main():
    root = Path(__file__).resolve().parents[1]
    wine = root / 'vendor/proton-wine'
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=wine / 'dlls/winhttp/cookie.c')
    args = parser.parse_args()
    source = args.source.read_text()
    helper = source[source.index('struct cookie\n'):]
    if helper.count('BOOL set_cookies(') != 1 or helper.count('DWORD add_cookie_headers(') != 1:
        raise RuntimeError('Wine cookie parser changed; update the extraction boundaries')
    sdk = subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()
    with tempfile.TemporaryDirectory(prefix='flagon-cookie-test-') as temporary:
        work = Path(temporary)
        test = work / 'probe.c'
        binary = work / 'probe'
        test.write_text(PREAMBLE + helper + PROBE)
        subprocess.run([
            str(root / 'vendor/llvm23/bin/clang'), '-arch', 'arm64', '-isysroot', sdk,
            '-std=gnu23', '-O1', '-g', '-Wall', '-Wextra', '-Werror',
            '-fsanitize=address,undefined', '-fno-sanitize-recover=all',
            '-I' + str(wine / 'include'), str(test), '-o', str(binary),
        ], check=True)
        env = os.environ.copy()
        # ASan reads common flags from all three variables, in this order.
        for options in ("ASAN_OPTIONS", "LSAN_OPTIONS", "UBSAN_OPTIONS"):
            env[options] = env.get(options, "") + ":detect_leaks=1:leak_check_at_exit=1:exitcode=77"
            if options != "LSAN_OPTIONS":
                env[options] += ":halt_on_error=1"
        subprocess.run([str(binary)], env=env, check=True, timeout=15)


if __name__ == '__main__':
    main()
