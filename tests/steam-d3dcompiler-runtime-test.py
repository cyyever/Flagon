#!/usr/bin/env python3
"""Check Wine installs and loads the bundled native shader compiler in both ABIs."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


REPO = Path(__file__).resolve().parents[1]
BUILD = REPO / 'vendor/proton-wine/build'
APP = Path(os.environ.get('FLAGON_APP_PATH', '/Applications/Flagon.app'))
CONTENTS = Path(os.environ.get('FLAGON_RUNTIME_CONTENTS', APP / 'Contents/Helpers/Game.app/Contents'))
ARCHES = (('i386', 'i686', 'syswow64'), ('x86_64', 'x86_64', 'system32'))
DLL = 'd3dcompiler_47.dll'

PROBE = r'''
#define COBJMACROS
#include <windows.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <string.h>

int main(void)
{
    static const char shader[] = "float4 main(float4 p : POSITION) : POSITION { return p; }";
    static const char invalid[] = "#error ordinary compilation failure\n";
    ID3DBlob *code = NULL, *errors = NULL;
    HMODULE compiler = GetModuleHandleW(L"d3dcompiler_47.dll");
    IMAGE_DOS_HEADER *dos = (IMAGE_DOS_HEADER *)compiler;
    HRESULT hr;
    unsigned int i;

    if (!compiler || !memcmp(dos + 1, "Wine builtin DLL", 16)
            || !memcmp(dos + 1, "Wine placeholder DLL", 20)) return 1;
    hr = D3DCompile(shader, sizeof(shader), NULL, NULL, NULL, "main", "vs_2_0", 0, 0, &code, &errors);
    if (FAILED(hr) || !code || !ID3D10Blob_GetBufferSize(code)) return 2;
    ID3D10Blob_Release(code);
    if (errors) ID3D10Blob_Release(errors);
    for (i = 0; i < 16; ++i)
    {
        code = errors = NULL;
        hr = D3DCompile(invalid, sizeof(invalid), NULL, NULL, NULL, "main", "vs_2_0", 0, 0, &code, &errors);
        if (SUCCEEDED(hr) || code || !errors) return 3;
        ID3D10Blob_Release(errors);
    }
    puts("PASS: native D3DCompile success and 16 ordinary compilation errors");
    return 0;
}
'''

SENTINEL = r'''
#include <windows.h>
__declspec(dllexport) unsigned int flagon_native_sentinel(void) { return 47; }
BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, void *reserved) { return TRUE; }
'''


def sha256(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def run(command, *, env, cwd, log, timeout=180):
    result = subprocess.run([str(arg) for arg in command], env=env, cwd=cwd,
                            capture_output=True, text=True, errors='replace', timeout=timeout)
    text = result.stdout + result.stderr
    log.write_text(text)
    if result.returncode:
        raise RuntimeError(f'{command[0]} exited {result.returncode}; see {log}\n{text[-8000:]}')
    return text


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-dir', type=Path, help='Keep logs in this new directory')
    args = parser.parse_args()
    if args.output_dir:
        work = args.output_dir.resolve()
        work.mkdir(parents=True, exist_ok=False)
    else:
        work = Path(tempfile.mkdtemp(prefix='flagon-steam-compiler-'))
    success = False
    env = None
    runtime = work / 'Game.app/Contents'

    def stop():
        if env is None:
            return
        server = runtime / 'Helpers/wineserver'
        subprocess.run([str(server), '-k'], env=env, capture_output=True, timeout=15)
        subprocess.run([str(server), '-w'], env=env, capture_output=True, timeout=30, check=True)

    def boot(label, update=False):
        run([runtime / 'MacOS/wine', 'wineboot', '-u' if update else '--init'],
            env=env, cwd=work, log=work / f'{label}-wineboot.log')
        stop()

    def check_installed():
        for arch, _, folder in ARCHES:
            actual = prefix / 'drive_c/windows' / folder / DLL
            if not actual.is_file() or sha256(actual) != expected[arch]:
                raise RuntimeError(f'{folder}: bundled native compiler was not installed unchanged')

    def probe(label):
        for arch, _, _ in ARCHES:
            output = run([runtime / 'MacOS/wine', work / f'probe-{arch}.exe'], env=env,
                         cwd=work, log=work / f'{label}-{arch}.log')
            if 'PASS: native D3DCompile success' not in output:
                raise RuntimeError(f'{arch}: compiler probe did not complete')
            if not re.search(r'Loaded [^\r\n]*d3dcompiler_47\.dll[^\r\n]*: native', output, re.I):
                raise RuntimeError(f'{arch}: native compiler load was not observed')
        stop()

    try:
        # Clone before adding negative-case files; the candidate/installed app is read-only.
        subprocess.run(['cp', '-cR', str(CONTENTS.parent), str(runtime.parent)], check=True)
        expected = {}
        for arch, _, _ in ARCHES:
            source = runtime / 'Resources/Wine' / f'{arch}-windows' / DLL
            expected[arch] = sha256(source)
            shutil.copy2(source, work / f'{arch}-{DLL}')
            # A different native filename must remain outside fake-DLL installation.
            shutil.copy2(source, source.with_name('flagon-unrelated-native.dll'))
        build_env = dict(os.environ, PATH=str(REPO / 'vendor/llvm23/bin') + os.pathsep + os.environ['PATH'],
                         CCACHE_DISABLE='1')
        (work / 'probe.c').write_text(PROBE)
        (work / 'sentinel.c').write_text(SENTINEL)
        for arch, triple, _ in ARCHES:
            common = [BUILD / 'tools/winegcc/winegcc', '--wine-objdir', '.', '-b', triple + '-w64-mingw32',
                      '-D_UCRT', '-D__WINESRC__', '-Iinclude', '-I../include', '-I../include/msvcrt']
            libraries = [f'dlls/winecrt0/{arch}-windows/libwinecrt0.a', '-lucrtbase', '-lkernel32', '-lntdll']
            run(common + ['-o', work / f'probe-{arch}.exe', work / 'probe.c', '-ld3dcompiler'] + libraries,
                env=build_env, cwd=BUILD, log=work / f'compile-{arch}.log')
            run(common + ['-shared', '-o', work / f'sentinel-{arch}.dll', work / 'sentinel.c'] + libraries,
                env=build_env, cwd=BUILD, log=work / f'sentinel-{arch}.log')
        prefix = work / 'prefix'
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(('DYLD_', 'WINE', 'WINETEST_'))}
        env.update(WINEPREFIX=str(prefix), WINEDEBUG='+loaddll', WINEDLLOVERRIDES='mscoree,mshtml=')
        boot('fresh')
        check_installed()
        probe('fresh')
        for _, _, folder in ARCHES:
            if (prefix / 'drive_c/windows' / folder / 'flagon-unrelated-native.dll').exists():
                raise RuntimeError('An unrelated native DLL was installed')

        # Protect user-installed native files even when their bytes differ from the bundle.
        for arch, _, folder in ARCHES:
            shutil.copy2(work / f'sentinel-{arch}.dll', prefix / 'drive_c/windows' / folder / DLL)
        boot('preserve-existing-native', update=True)
        for arch, _, folder in ARCHES:
            if sha256(prefix / 'drive_c/windows' / folder / DLL) != sha256(work / f'sentinel-{arch}.dll'):
                raise RuntimeError('Wine overwrote an existing native compiler')

        # Wrong-architecture files and additional WINEDLLPATH roots cannot use the exception.
        extra = work / 'extra-dll-path'
        for arch, _, folder in ARCHES:
            (prefix / 'drive_c/windows' / folder / DLL).unlink()
            other = 'x86_64' if arch == 'i386' else 'i386'
            shutil.copy2(work / f'{other}-{DLL}', runtime / 'Resources/Wine' / f'{arch}-windows' / DLL)
            (extra / f'{arch}-windows').mkdir(parents=True)
            shutil.copy2(work / f'{arch}-{DLL}', extra / f'{arch}-windows' / DLL)
        env['WINEDLLPATH'] = str(extra)
        boot('reject-wrong-arch-and-extra-path', update=True)
        for _, _, folder in ARCHES:
            if (prefix / 'drive_c/windows' / folder / DLL).exists():
                raise RuntimeError('Wrong-architecture or external native compiler was installed')
        del env['WINEDLLPATH']
        for arch, _, _ in ARCHES:
            shutil.copy2(work / f'{arch}-{DLL}', runtime / 'Resources/Wine' / f'{arch}-windows' / DLL)

        relocated = work / 'relocated/Game.app'
        relocated.parent.mkdir()
        shutil.move(str(runtime.parent), str(relocated))
        runtime = relocated / 'Contents'
        boot('relocated', update=True)
        check_installed()
        probe('relocated')
        success = True
        print('PASS: native Steam compiler32/64, native-file protection, '
              'wrong-architecture/external-file rejection, relocation, and default DLL loading')
    finally:
        stop()
        if success and not args.output_dir:
            shutil.rmtree(work)
        else:
            print(f'Test evidence: {work}', flush=True)


if __name__ == '__main__':
    main()
