#!/usr/bin/env python3
"""Exercise Wine's actual PEM block importer with ASan and UBSan."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile


PREAMBLE = r'''
#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "wine/list.h"
typedef int BOOL;
typedef uint32_t DWORD;
typedef unsigned char BYTE;
typedef size_t SIZE_T;
typedef const char *LPCSTR;
#define TRUE 1
#define FALSE 0
#define max(a,b) ((a) > (b) ? (a) : (b))
#define TRACE(...) do { if (0) printf(__VA_ARGS__); } while (0)
'''

PROBE = r'''
static void clear_root_certs(void)
{
    struct list *entry;
    while ((entry = list_head(&root_cert_list)))
    {
        struct root_cert *cert = LIST_ENTRY(entry, struct root_cert, entry);
        list_remove(entry);
        free(cert);
    }
}

int main(void)
{
    const char *inputs[] = {
        "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n",
        "-----END CERTIFICATE-----\n",
        "-----BEGIN CERTIFICATE-----\nTWE=\n-----END CERTIFICATE-----\n-----END CERTIFICATE-----\n"
    };
    for (unsigned i = 0; i < sizeof(inputs) / sizeof(*inputs); ++i)
    {
        FILE *file = tmpfile();
        assert(file);
        assert(fputs(inputs[i], file) >= 0);
        rewind(file);
        int fd = dup(fileno(file));
        assert(fd >= 0);
        fclose(file);
        import_certs_from_file(fd);
        unsigned count = 0;
        struct list *entry;
        while ((entry = list_head(&root_cert_list)))
        {
            struct root_cert *cert = LIST_ENTRY(entry, struct root_cert, entry);
            assert(cert->size == 2 && !memcmp(cert->data, "Ma", 2));
            list_remove(entry);
            free(cert);
            ++count;
        }
        assert(count == (i == 2 ? 1u : 0u));
    }
    puts("PASS empty/orphan PEM markers rejected; populated block imported once");

    /* Verify macOS root cert DER cache round-trip, stamp invalidation, and corruption handling. */
    char cache_path[128];
    snprintf(cache_path, sizeof(cache_path), "/tmp/flagon-cert-cache-test-%d.bin", (int)getpid());
    unlink(cache_path);
    int64_t stamp[4] = { 0 };
    compute_osx_keychain_stamps(stamp);
    int64_t wrong_stamp[4] = { stamp[0] ^ 1, stamp[1], stamp[2], stamp[3] };
    BYTE *c1 = add_cert(16);
    BYTE *c2 = add_cert(20);
    memcpy(c1, "0123456789abcdef", 16);
    memcpy(c2, "ABCDEFGHIJKLMNOPQRST", 20);
    save_osx_root_certs_cache(cache_path, stamp);
    clear_root_certs();

    assert(!load_osx_root_certs_cache(cache_path, wrong_stamp));
    assert(list_empty(&root_cert_list));
    assert(load_osx_root_certs_cache(cache_path, stamp));
    struct root_cert *r1 = LIST_ENTRY(list_head(&root_cert_list), struct root_cert, entry);
    struct root_cert *r2 = LIST_ENTRY(list_tail(&root_cert_list), struct root_cert, entry);
    assert(r1 != r2 && r1->size == 16 && !memcmp(r1->data, "0123456789abcdef", 16));
    assert(r2->size == 20 && !memcmp(r2->data, "ABCDEFGHIJKLMNOPQRST", 20));
    clear_root_certs();

    /* Truncated cache must fail cleanly without leaking. */
    assert(truncate(cache_path, sizeof(struct osx_root_cert_cache_header) + 2) == 0);
    assert(!load_osx_root_certs_cache(cache_path, stamp));
    clear_root_certs();
    unlink(cache_path);
    puts("PASS macOS root cert DER cache round-trips, invalidates on stamp change, and rejects truncation");
    return 0;
}
'''


def main():
    root = Path(__file__).resolve().parents[1]
    wine = root / "vendor/proton-wine"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=wine / "dlls/crypt32/unixlib.c")
    args = parser.parse_args()
    source = args.source.read_text()
    start = source.index("struct root_cert\n")
    end = source.index("static void import_certs_from_path(LPCSTR path, BOOL allow_dir);", start)
    helper = source[start:end]
    if helper.count("static void import_certs_from_file(") != 1:
        raise RuntimeError("Wine PEM importer changed; update the extraction boundaries")
    cache_start = source.index("struct osx_root_cert_cache_header\n")
    cache_end = source.index("static void load_root_certs(void)", cache_start)
    cache_helper = source[cache_start:cache_end].replace("#endif", "")
    sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
    with tempfile.TemporaryDirectory(prefix="flagon-pem-test-") as temporary:
        work = Path(temporary)
        test = work / "probe.c"
        binary = work / "probe"
        test.write_text(PREAMBLE + helper + "\n" + cache_helper + "\n" + PROBE)
        subprocess.run([
            str(root / "vendor/llvm23/bin/clang"), "-arch", "arm64", "-isysroot", sdk,
            "-std=gnu23", "-O1", "-g", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            "-I" + str(wine / "include"), str(test), "-o", str(binary),
        ], check=True)
        env = os.environ.copy()
        # ASan reads common flags from all three variables, in this order.
        for options in ("ASAN_OPTIONS", "LSAN_OPTIONS", "UBSAN_OPTIONS"):
            env[options] = env.get(options, "") + ":detect_leaks=1:leak_check_at_exit=1:exitcode=77"
            if options != "LSAN_OPTIONS":
                env[options] += ":halt_on_error=1"
        subprocess.run([str(binary)], env=env, check=True, timeout=15)


if __name__ == "__main__":
    main()
