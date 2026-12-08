#!/usr/bin/env python3
"""Exercise Wine's actual PEM block importer with ASan and UBSan."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile


PREAMBLE = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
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
    sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
    with tempfile.TemporaryDirectory(prefix="flagon-pem-test-") as temporary:
        work = Path(temporary)
        test = work / "probe.c"
        binary = work / "probe"
        test.write_text(PREAMBLE + helper + PROBE)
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
