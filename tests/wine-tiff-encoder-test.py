#!/usr/bin/env python3
"""Exercise Wine's actual TIFF scanline writer with allocation accounting and sanitizers."""

import argparse
import os
import hashlib
from pathlib import Path
import subprocess
import tempfile


PREAMBLE = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint8_t BYTE;
typedef uint32_t DWORD, UINT;
typedef int32_t HRESULT;
typedef void *tdata_t;
#define CDECL
#define S_OK 0
#define E_OUTOFMEMORY ((HRESULT)0x8007000e)
struct encoder { int unused; };
struct pixel_format { UINT bpp, bps, samples; int reverse_bgr; };
struct tiff_encoder {
    struct encoder iface;
    struct { UINT width; } encoder_frame;
    const struct pixel_format *format;
    void *tiff;
    UINT lines_written;
};
static struct tiff_encoder *impl_from_encoder(struct encoder *iface) { return (void *)iface; }
static unsigned allocations, releases, outstanding;
static int fail_allocation;
static void *tracked_malloc(size_t size)
{
    if (fail_allocation) return NULL;
    void *buffer = malloc(size);
    assert(buffer);
    ++allocations;
    ++outstanding;
    return buffer;
}
static void tracked_free(void *buffer)
{
    if (!buffer) return;
    assert(outstanding);
    --outstanding;
    ++releases;
    free(buffer);
}
static BYTE written_rows[3][64];
static UINT expected_size, calls;
static int TIFFWriteScanline(void *tiff, tdata_t data, UINT row, unsigned sample)
{
    assert(tiff && !sample && row < 3 && expected_size <= sizeof(written_rows[0]));
    memcpy(written_rows[row], data, expected_size);
    ++calls;
    return 1;
}
#define malloc tracked_malloc
#define free tracked_free
'''

PROBE = r'''
#undef malloc
#undef free
static void check_format(UINT samples, int reverse)
{
    struct pixel_format format = {samples * 8, 8, samples, reverse};
    struct tiff_encoder encoder = {{0}, {5}, &format, &format, 0};
    BYTE pixels[3][64], original[3][64];
    UINT stride = 5 * samples + 5;
    for (UINT row = 0; row < 3; ++row)
        for (UINT i = 0; i < stride; ++i) ((BYTE *)pixels)[row * stride + i] = row * 61 + i;
    memcpy(original, pixels, sizeof(pixels));
    expected_size = 5 * samples;
    calls = 0;
    for (unsigned repeat = 0; repeat < 100; ++repeat)
    {
        encoder.lines_written = 0;
        assert(tiff_encoder_write_lines(&encoder.iface, (BYTE *)pixels, 1, stride) == S_OK);
        assert(tiff_encoder_write_lines(&encoder.iface, (BYTE *)pixels + stride, 2, stride) == S_OK);
        assert(encoder.lines_written == 3);
        if (outstanding)
        {
            fprintf(stderr, "FAIL: %u temporary scanline allocations remain after successful write\n", outstanding);
            exit(1);
        }
        for (UINT row = 0; row < 3; ++row)
            for (UINT i = 0; i < expected_size; ++i)
            {
                UINT component = i % samples;
                UINT source = reverse && component < 3 ? i - component + 2 - component : i;
                assert(written_rows[row][i] == ((BYTE *)pixels)[row * stride + source]);
            }
    }
    assert(calls == 300 && !memcmp(original, pixels, sizeof(pixels)));
    encoder.lines_written = calls = 0;
    assert(tiff_encoder_write_lines(&encoder.iface, (BYTE *)pixels, 0, stride) == S_OK);
    assert(!calls && !encoder.lines_written && !outstanding);
    if (reverse)
    {
        fail_allocation = 1;
        assert(tiff_encoder_write_lines(&encoder.iface, (BYTE *)pixels, 1, stride) == E_OUTOFMEMORY);
        assert(!calls && !encoder.lines_written && !outstanding);
        fail_allocation = 0;
    }
}
int main(void)
{
    check_format(3, 1);
    check_format(4, 1);
    check_format(3, 0);
    check_format(4, 0);
    assert(allocations == releases && !outstanding);
    printf("PASS: 24/32-bit BGR/RGB scanlines, split writes, padding, empty writes, allocation failure; %u allocations/%u frees\n", allocations, releases);
    return 0;
}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cc', default=str(Path(__file__).resolve().parents[1]
                                          / 'vendor/llvm23/bin/clang'))
    parser.add_argument('--source', type=Path, default=Path(__file__).resolve().parents[1]
                        / 'vendor/proton-wine/dlls/windowscodecs/libtiff.c')
    args = parser.parse_args()
    text = args.source.read_text()
    start = text.index('static HRESULT CDECL tiff_encoder_write_lines(')
    end = text.index('\nstatic HRESULT CDECL tiff_encoder_commit_frame(', start)
    function = text[start:end]
    print('Actual source SHA256:', hashlib.sha256(args.source.read_bytes()).hexdigest(), flush=True)
    with tempfile.TemporaryDirectory(prefix='flagon-tiff-encoder-') as temporary:
        work = Path(temporary)
        source = work / 'probe.c'
        source.write_text(PREAMBLE + function + PROBE)
        executable = work / 'probe'
        subprocess.run([args.cc, '-std=c11', '-O1', '-g', '-fsanitize=address,undefined',
                        '-fno-omit-frame-pointer', str(source), '-o', str(executable)], check=True)
        env = os.environ.copy()
        # ASan reads common flags from all three variables, in this order.
        for options in ("ASAN_OPTIONS", "LSAN_OPTIONS", "UBSAN_OPTIONS"):
            env[options] = env.get(options, "") + ":detect_leaks=1:leak_check_at_exit=1:exitcode=77"
            if options != "LSAN_OPTIONS":
                env[options] += ":halt_on_error=1"
        subprocess.run([str(executable)], env=env, check=True)


if __name__ == '__main__':
    main()
