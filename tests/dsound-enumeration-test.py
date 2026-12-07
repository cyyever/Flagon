#!/usr/bin/env python3
"""Check real DirectSound enumeration lifetime and heap use in both PE architectures.

Requires stable active playback and capture endpoints. This only enumerates devices;
it does not play audio or open a recording stream.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


PROBE = r'''
#define COBJMACROS
#include <windows.h>
#include <mmsystem.h>
#include <dsound.h>
#include <malloc.h>
#include <stdio.h>
#include <string.h>

struct enumeration { unsigned int calls, devices, errors; BOOL stop, capture, wide, recurse; const GUID *pointers[64]; GUID values[64]; };
struct heap_state { SIZE_T blocks, bytes, sized; };
static unsigned int failures;
static struct enumeration enumerate(BOOL capture, BOOL wide, BOOL stop, BOOL recurse);

static BOOL callback_common(GUID *guid, const void *description, const void *module, void *arg)
{
    struct enumeration *state = arg;
    if (!description || !module || (!state->calls && guid)) ++state->errors;
    ++state->calls;
    if (guid && state->devices < 64)
    {
        state->pointers[state->devices] = guid;
        state->values[state->devices++] = *guid;
        if (state->recurse)
        {
            GUID expected = *guid;
            enumerate(state->capture, state->wide, FALSE, FALSE);
            if (memcmp(guid, &expected, sizeof(GUID))) ++state->errors;
        }
    }
    return !state->stop;
}
static BOOL CALLBACK callback_w(GUID *guid, const WCHAR *description, const WCHAR *module, void *arg)
{ return callback_common(guid, description, module, arg); }
static BOOL CALLBACK callback_a(GUID *guid, const char *description, const char *module, void *arg)
{ return callback_common(guid, description, module, arg); }

static struct enumeration enumerate(BOOL capture, BOOL wide, BOOL stop, BOOL recurse)
{
    struct enumeration state = {0};
    HRESULT hr;
    unsigned int i;
    state.stop = stop;
    state.capture = capture;
    state.wide = wide;
    state.recurse = recurse;
    if (capture) hr = wide ? DirectSoundCaptureEnumerateW(callback_w, &state)
                          : DirectSoundCaptureEnumerateA(callback_a, &state);
    else hr = wide ? DirectSoundEnumerateW(callback_w, &state) : DirectSoundEnumerateA(callback_a, &state);
    if (hr != DS_OK || state.errors || (stop && state.calls != 1))
    {
        printf("API FAILURE capture=%u wide=%u stop=%u hr=%#lx calls=%u errors=%u\n",
                capture, wide, stop, hr, state.calls, state.errors);
        ++failures;
    }
    /* Preserve Wine's existing borrowed-GUID lifetime through return to the caller. */
    for (i = 0; i < state.devices; ++i)
        if (memcmp(state.pointers[i], &state.values[i], sizeof(GUID)))
        {
            puts("Returned GUID pointer changed before another enumeration");
            ++failures;
        }
    return state;
}

static struct heap_state snapshot(SIZE_T target_size)
{
    struct heap_state state = {0};
    PROCESS_HEAP_ENTRY entry = {0};
    HANDLE heap = (HANDLE)_get_heap_handle();
    if (!HeapLock(heap)) { ++failures; return state; }
    while (HeapWalk(heap, &entry))
        if (entry.wFlags & PROCESS_HEAP_ENTRY_BUSY)
        {
            ++state.blocks;
            state.bytes += entry.cbData;
            if (entry.cbData == target_size) ++state.sized;
        }
    if (GetLastError() != ERROR_NO_MORE_ITEMS) ++failures;
    HeapUnlock(heap);
    return state;
}

struct thread_context { HANDLE start; BOOL capture, wide; };

static DWORD WINAPI concurrent_enumeration(void *arg)
{
    const struct thread_context *context = arg;
    unsigned int i, errors = 0;
    HRESULT hr = CoInitialize(NULL);
    if (FAILED(hr)) return 1;
    WaitForSingleObject(context->start, INFINITE);
    for (i = 0; i < 128; ++i)
    {
        struct enumeration state = {0};
        state.stop = i % 2;
        if (context->capture)
            hr = context->wide ? DirectSoundCaptureEnumerateW(callback_w, &state)
                               : DirectSoundCaptureEnumerateA(callback_a, &state);
        else hr = context->wide ? DirectSoundEnumerateW(callback_w, &state)
                                : DirectSoundEnumerateA(callback_a, &state);
        if (hr != DS_OK || state.errors || !state.calls || (state.stop && state.calls != 1)) ++errors;
        /* Other threads can enumerate again immediately; consume GUIDs only inside the callback. */
    }
    CoUninitialize();
    return errors;
}

static BOOL test_concurrent(void)
{
    struct thread_context contexts[4];
    HANDLE threads[4], start = CreateEventW(NULL, TRUE, FALSE, NULL);
    unsigned int i, created = 0, errors = 0;
    DWORD code;
    if (!start) return FALSE;
    for (i = 0; i < 4; ++i)
    {
        contexts[i].start = start;
        contexts[i].capture = i / 2;
        contexts[i].wide = i % 2;
        threads[i] = CreateThread(NULL, 0, concurrent_enumeration, &contexts[i], 0, NULL);
        if (!threads[i]) break;
        ++created;
    }
    SetEvent(start);
    if (created && WaitForMultipleObjects(created, threads, TRUE, 30000) != WAIT_OBJECT_0)
    {
        puts("Concurrent enumeration did not finish");
        ExitProcess(1);
    }
    for (i = 0; i < created; ++i)
    {
        if (!GetExitCodeThread(threads[i], &code) || code) ++errors;
        CloseHandle(threads[i]);
    }
    CloseHandle(start);
    printf("CONCURRENT threads=%u failures=%u\n", created, errors);
    return created == 4 && !errors;
}

int main(void)
{
    unsigned int capture, wide, stop, i, batch, tested = 0;
    HRESULT hr = CoInitialize(NULL);
    if (FAILED(hr)) return 2;
    for (capture = 0; capture < 2; ++capture)
    {
        struct enumeration full = enumerate(capture, TRUE, FALSE, FALSE);
        if (!full.devices)
        {
            printf("NO ACTIVE DEVICES capture=%u; this flow was not exercised\n", capture);
            continue;
        }
        printf("FLOW capture=%u callbacks=%u real_devices=%u expected_array_bytes=%u\n",
                capture, full.calls, full.devices, (unsigned int)(full.calls * sizeof(GUID)));
        for (wide = 0; wide < 2; ++wide)
            for (stop = 0; stop < 2; ++stop)
            {
                ++tested;
                for (i = 0; i < 16; ++i) enumerate(capture, wide, stop, FALSE);
                snapshot(full.calls * sizeof(GUID));
                for (batch = 0; batch < 3; ++batch)
                {
                    struct heap_state before = snapshot(full.calls * sizeof(GUID)), after;
                    for (i = 0; i < 32; ++i) enumerate(capture, wide, stop, FALSE);
                    after = snapshot(full.calls * sizeof(GUID));
                    printf("BATCH capture=%u wide=%u stop=%u batch=%u blocks=%Iu->%Iu bytes=%Iu->%Iu sized=%Iu->%Iu\n",
                            capture, wide, stop, batch, before.blocks, after.blocks, before.bytes, after.bytes,
                            before.sized, after.sized);
                    if (before.blocks != after.blocks || before.bytes != after.bytes) ++failures;
                }
            }
    }
    for (capture = 0; capture < 2; ++capture)
        for (wide = 0; wide < 2; ++wide)
        {
            unsigned int before = failures;
            for (i = 0; i < 32; ++i) enumerate(capture, wide, FALSE, TRUE);
            printf("REENTRANT capture=%u wide=%u failures=%u\n", capture, wide, failures - before);
        }
    if (!test_concurrent()) ++failures;
    CoUninitialize();
    printf("RESULT tested_modes=%u failures=%u\n", tested, failures);
    return tested != 8 || failures ? 1 : 0;
}
'''


def run(command, *, environment, cwd, log, timeout=180):
    result = subprocess.run([str(arg) for arg in command], cwd=cwd, env=environment,
                            capture_output=True, text=True, errors='replace', timeout=timeout)
    output = result.stdout + result.stderr
    log.write_text(output)
    return result.returncode, output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-dir', type=Path, help='Keep results in this new directory')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    build = root / 'vendor/proton-wine/build'
    app = Path(os.environ.get('FLAGON_APP_PATH', '/Applications/Flagon.app'))
    contents = Path(os.environ.get('FLAGON_RUNTIME_CONTENTS', app / 'Contents/Helpers/Game.app/Contents'))
    wine, server = contents / 'MacOS/wine', contents / 'Helpers/wineserver'
    for path in (wine, server, build / 'tools/winegcc/winegcc'):
        if not path.is_file():
            raise RuntimeError(f'Required runtime/build tool is missing: {path}')
    if args.output_dir:
        work = args.output_dir.resolve()
        work.mkdir(parents=True, exist_ok=False)
    else:
        work = Path(tempfile.mkdtemp(prefix='flagon-dsound-enumeration-'))
    build_environment = dict(os.environ, PATH=str(root / 'vendor/llvm23/bin') + os.pathsep + os.environ['PATH'],
                             CCACHE_DISABLE='1')
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith(('DYLD_', 'WINE'))}
    environment.update(WINEPREFIX=str(work / 'prefix'), WINESERVER=str(server), WINEDEBUG='+loaddll',
                       WINEDLLOVERRIDES='mscoree,mshtml=')
    results = []
    success = False
    try:
        source = work / 'probe.c'
        source.write_text(PROBE)
        executables = []
        for arch, triple in (('i386', 'i686'), ('x86_64', 'x86_64')):
            executable = work / f'probe-{arch}.exe'
            command = [build / 'tools/winegcc/winegcc', '-o', executable, '--wine-objdir', '.',
                       '-b', triple + '-w64-mingw32', '-D_UCRT', '-D__WINESRC__',
                       '-Iinclude', '-I../include', '-I../include/msvcrt', source, '-ldsound', '-lole32',
                       f'dlls/winecrt0/{arch}-windows/libwinecrt0.a', '-lucrtbase', '-lkernel32', '-lntdll']
            code, output = run(command, environment=build_environment, cwd=build,
                               log=work / f'compile-{arch}.log')
            if code:
                raise RuntimeError(f'{arch} fixture compilation failed:\n{output}')
            executables.append((arch, executable))
        code, output = run([wine, 'wineboot', '--init'], environment=environment, cwd=work,
                           log=work / 'wineboot.log')
        if code:
            raise RuntimeError(f'Private prefix initialization failed:\n{output[-8000:]}')
        for arch, executable in executables:
            code, output = run([wine, executable], environment=environment, cwd=work,
                               log=work / f'{arch}.log')
            summaries = re.findall(r'RESULT tested_modes=(\d+) failures=(\d+)', output)
            recursive = re.findall(r'REENTRANT capture=\d wide=\d failures=(\d+)', output)
            loaded = re.findall(r'Loaded [^\r\n]*dsound\.dll[^\r\n]*: builtin', output, re.I)
            concurrent = re.findall(r'CONCURRENT threads=(\d+) failures=(\d+)', output)
            valid = (code == 0 and summaries == [('8', '0')]
                     and recursive == ['0'] * 4 and concurrent == [('4', '0')] and len(loaded) == 1)
            results.append({'architecture': arch, 'exit_code': code, 'passed': valid,
                            'dll_sha256': hashlib.sha256((contents / 'Resources/Wine'
                                / f'{arch}-windows/dsound.dll').read_bytes()).hexdigest(),
                            'summaries': summaries, 'reentrant_failures': recursive,
                            'concurrent': concurrent, 'load_proof': loaded})
            print(f'{arch}: {summaries}, recursive callback failures={recursive}', flush=True)
        if not all(item['passed'] for item in results):
            raise RuntimeError('DirectSound regression failed; stable active playback and capture '
                               f'devices are required. Logs: {work}')
        success = True
        print('PASS: both PE architectures, A/W playback/capture enumeration, early stop, '
              'bounded heap use, borrowed GUID lifetime, recursive callbacks and concurrent calls')
    finally:
        (work / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
        # This environment always points at the prefix created by this invocation.
        subprocess.run([str(server), '-k'], env=environment, capture_output=True, timeout=15)
        subprocess.run([str(server), '-w'], env=environment, capture_output=True, timeout=30, check=True)
        if success and not args.output_dir:
            shutil.rmtree(work)
        else:
            print(f'Test evidence: {work}', flush=True)


if __name__ == '__main__':
    main()
