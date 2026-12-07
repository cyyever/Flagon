#!/usr/bin/env python3
"""Run Wine's WM allocator, streaming and compressed/raw media tests in both PE ABIs."""

import os
from pathlib import Path
import re
import subprocess
import tempfile


REPO = Path(__file__).resolve().parents[1]
WINE_SOURCE = REPO / 'vendor/proton-wine'
WINE_BUILD = WINE_SOURCE / 'build'
APP = Path(os.environ.get('FLAGON_APP_PATH', '/Applications/Flagon.app'))
CONTENTS = Path(os.environ.get('FLAGON_RUNTIME_CONTENTS', APP / 'Contents/Helpers/Game.app/Contents'))
WINE = Path(os.environ.get('FLAGON_WINE', CONTENTS / 'MacOS/wine'))
SERVER = Path(os.environ.get('WINESERVER', os.environ.get('FLAGON_WINESERVER', CONTENTS / 'Helpers/wineserver')))
CASES = ('allocator', 'allocator_failure', 'streaming', 'compressed_output', 'rawvideo_file')


def run(command, *, environment, cwd, timeout=120):
    result = subprocess.run([str(arg) for arg in command], cwd=cwd, env=environment,
                            capture_output=True, text=True, errors='replace', timeout=timeout)
    output = result.stdout + result.stderr
    if result.returncode:
        raise RuntimeError(f'{command[0]} exited {result.returncode}:\n{output}')
    return output


def main():
    for path in (WINE, SERVER, WINE_BUILD / 'tools/winegcc/winegcc', WINE_BUILD / 'tools/wrc/wrc'):
        if not path.is_file():
            raise RuntimeError(f'Required runtime/build tool is missing: {path}')
    source = (WINE_SOURCE / 'dlls/wmvcore/tests/wmvcore.c').read_text()
    marker = 'START_TEST(wmvcore)'
    if source.count(marker) != 1:
        raise RuntimeError('WM test entry point changed; update the focused suite selector')
    # Keep the upstream assertions, fixtures and copyright notice while
    # selecting the synchronous media entrypoints for this regression suite.
    source = source.split(marker)[0] + marker + '''
{
    HRESULT hr = CoInitialize(0);
    ok(hr == S_OK, "CoInitialize returned %#lx.\\n", hr);
    if (FAILED(hr)) return;
    LoadLibraryW(L"user32.dll");
    winetest_mute_threshold = 3;
''' + ''.join(f'    test_sync_reader_{case}();\n' for case in CASES) + '''
    CoUninitialize();
}
'''
    build_env = dict(os.environ, PATH=str(REPO / 'vendor/llvm23/bin') + os.pathsep + os.environ['PATH'])
    with tempfile.TemporaryDirectory(prefix='flagon-wmvcore-') as temporary:
        work = Path(temporary)
        test_source = work / 'wmvcore.c'
        test_source.write_text(source)
        resources = work / 'rsrc.res'
        run([WINE_BUILD / 'tools/wrc/wrc', '-u', '-o', resources, '--nostdinc',
             '-I../dlls/wmvcore/tests', '-Iinclude', '-I../include', '-I../include/msvcrt',
             '-D_MSVCR_VER=0', '-D__WINESRC__', '../dlls/wmvcore/tests/rsrc.rc'],
            environment=build_env, cwd=WINE_BUILD)
        executables = []
        for arch, triple in (('i386', 'i686'), ('x86_64', 'x86_64')):
            executable = work / f'wmvcore-{arch}.exe'
            run([WINE_BUILD / 'tools/winegcc/winegcc', '-o', executable, '--wine-objdir', '.',
                 '-b', triple + '-w64-mingw32', '-D_UCRT', '-D__WINESRC__', '-DSTANDALONE',
                 '-Iinclude', '-I../include', '-I../include/msvcrt', test_source, resources,
                 '-lole32', '-lshcore', '-lwmvcore', '-luser32', '-luuid',
                 f'dlls/winecrt0/{arch}-windows/libwinecrt0.a', '-lucrtbase', '-lkernel32', '-lntdll',
                 '-Wl,--gc-sections', '-ffunction-sections'], environment=build_env, cwd=WINE_BUILD)
            executables.append((arch, executable))

        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith(('DYLD_', 'WINE', 'WINETEST_'))}
        environment.update(WINEPREFIX=str(work / 'prefix'), WINESERVER=str(SERVER), WINEDEBUG='-all',
                           WINEDLLOVERRIDES='wmvcore=b;mscoree,mshtml=',
                           WINETEST_PLATFORM='wine', WINETEST_DEBUG='1')
        try:
            run([WINE, 'wineboot', '--init'], environment=environment, cwd=work)
            for arch, executable in executables:
                output = run([WINE, executable, 'wmvcore'], environment=environment, cwd=work)
                summaries = re.findall(r'\bwmvcore: (\d+) tests executed \([^\n]*, (\d+) failures\), (\d+) skipped\.',
                                       output)
                if (len(summaries) != 1 or int(summaries[0][0]) == 0
                        or summaries[0][1:] != ('0', '0')):
                    raise RuntimeError(f'{arch}: no successful WM test summary:\n{output}')
                print(f'{arch}: {output.strip()}', flush=True)
        finally:
            subprocess.run([str(SERVER), '-k'], env=environment, capture_output=True, timeout=15)
            subprocess.run([str(SERVER), '-w'], env=environment, capture_output=True, timeout=30, check=True)
    print('PASS: Wine WM media/allocator conformance in both PE architectures')


if __name__ == '__main__':
    main()
