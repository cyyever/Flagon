#!/usr/bin/env python3
"""Check the package dependency guard with real, never-executed PE fixtures."""

import argparse
import importlib.util
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
VERIFY = ROOT / 'cmake/scripts/VerifyPEImports.py'


def run(command, *, env=None, success=True):
    result = subprocess.run([str(item) for item in command], env=env,
                            capture_output=True, text=True)
    assert (result.returncode == 0) == success, (
        f'{command}\n{result.stdout}\n{result.stderr}')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--llvm-bin', type=Path, default=ROOT / 'vendor/llvm23/bin')
    parser.add_argument('--winebuild', type=Path,
                        default=ROOT / 'vendor/proton-wine/build/tools/winebuild/winebuild')
    args = parser.parse_args()
    missing = [path for path in (args.llvm_bin / 'clang', args.llvm_bin / 'ld.lld', args.winebuild)
               if not path.is_file() or not os.access(path, os.X_OK)]
    if missing:
        parser.error('required fixture tools are missing or not executable: ' +
                     ', '.join(map(str, missing)) +
                     '; build the Wine tools or pass --llvm-bin and --winebuild')
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location('verify_pe_imports', VERIFY)
    verifier = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(verifier)
    cases = 0
    with tempfile.TemporaryDirectory(prefix='flagon-pe-closure-') as temporary:
        work = Path(temporary)
        app = work / 'Flagon.app'
        contents = app / 'Contents/Helpers/Game.app/Contents'
        known = 'api-ms-flagon-known-l1-1-0.dll'
        unknown = 'api-ms-flagon-unknown-l1-1-0.dll'
        (work / 'provider.c').write_text('__declspec(dllexport) int dependency(void) { return 3; }\n')
        (work / 'consumer.c').write_text(
            '__declspec(dllimport) int dependency(void);\n'
            '__declspec(dllexport) int api(void) { return dependency(); }\n')
        # Wine's actual schema writer supplies the binary representation. The
        # contract's final revision differs, as supported by Wine's resolver.
        schema = work / 'apisetschema.spec'
        schema.write_text('apiset api-ms-flagon-known-l1-1-9 = '
                          'provider.dll special.cpl:alternate.dll\n')
        forwarder = work / 'forwarder.def'
        forwarder.write_text('EXPORTS\n forward=not_a_hard_dependency.missing\n')
        fixtures = {}
        for arch, target, emulation in (
                ('i386-windows', 'i686-w64-windows-gnu', 'i386pe'),
                ('x86_64-windows', 'x86_64-w64-windows-gnu', 'i386pep')):
            output = work / arch
            output.mkdir()
            packaged = contents / 'Resources/Wine' / arch
            packaged.mkdir(parents=True)
            for source in ('provider', 'consumer'):
                run([args.llvm_bin / 'clang', '--no-default-config', f'--target={target}',
                     '-fno-stack-protector', '-O1', '-c', work / f'{source}.c',
                     '-o', output / f'{source}.o'])
            link = [args.llvm_bin / 'ld.lld', '-m', emulation, '--dll', '--entry=',
                    '--no-insert-timestamp', '--gc-sections']
            for name in ('provider.dll', known, unknown):
                run([*link, '-o', output / name, output / 'provider.o',
                     f'--out-implib={output / (name + ".a")}'])
                run([*link, '-o', output / (name + '.consumer'), output / 'consumer.o',
                     output / (name + '.a')])
            shutil.copy2(output / 'provider.dll', packaged / 'provider.dll')
            run([args.winebuild, '--dll', '--data-only', '-b', target.replace('windows-gnu', 'mingw32'),
                 '-E', schema, '-o', packaged / 'apisetschema.dll'])
            run([*link, '-o', packaged / 'forwarder.dll', forwarder])
            fixtures[arch] = (output, packaged)

        def check(name, expected=None):
            nonlocal cases
            report = verifier.audit(contents)
            if expected is None:
                assert report['status'] == 'PASS', report['errors']
            else:
                assert report['status'] == 'FAIL', name
                assert any(expected in error for error in report['errors']), report['errors']
            cases += 1
            print(f'PASS {name}')

        check('export forwarders are not unconditional hard imports')
        for arch, (output, packaged) in fixtures.items():
            client = packaged / 'client.cpl'
            client.write_bytes((output / 'provider.dll.consumer').read_bytes())
            check(f'{arch}: ordinary import')
            provider = packaged / 'provider.dll'
            original = provider.read_bytes()
            provider.unlink()
            check(f'{arch}: missing ordinary dependency', f'{arch}/client.cpl: missing provider.dll')
            provider.write_bytes(original)
            client.write_bytes((output / (known + '.consumer')).read_bytes())
            check(f'{arch}: known API-set maps to packaged target')
            provider.unlink()
            check(f'{arch}: missing API-set target', 'API-set target provider.dll')
            provider.write_bytes(original)
            client.rename(packaged / 'special.cpl')
            check(f'{arch}: importer-specific API-set target', 'API-set target alternate.dll')
            (packaged / 'alternate.dll').write_bytes(original)
            check(f'{arch}: importer-specific target available')
            (packaged / 'alternate.dll').unlink()
            (packaged / 'special.cpl').rename(client)
            client.write_bytes((output / (unknown + '.consumer')).read_bytes())
            check(f'{arch}: unknown API-set is not exempt', f'missing {unknown}')
            (packaged / unknown).write_bytes(original)
            check(f'{arch}: unknown API-set may resolve to a real DLL')
            (packaged / unknown).unlink()
            for extension in ('.exe', '.dll', '.drv', '.acm', '.sys', '.ocx', '.unusual', ''):
                renamed = client.with_name('consumer' + extension)
                client.rename(renamed)
                check(f'{arch}: scan PE extension {extension or "(none)"}', f'missing {unknown}')
                renamed.rename(client)
            client.unlink()
            other = next(value[0] for key, value in fixtures.items() if key != arch)
            provider.write_bytes((other / 'provider.dll').read_bytes())
            check(f'{arch}: wrong-ABI provider', 'wrong machine')
            provider.write_bytes(original[:64])
            check(f'{arch}: truncated PE is rejected', 'not a PE image')
            invalid = bytearray(original)
            pe_offset, = struct.unpack_from('<I', invalid, 60)
            optional = pe_offset + 24
            count_offset = optional + (108 if arch == 'x86_64-windows' else 92)
            struct.pack_into('<I', invalid, count_offset, 1000)
            provider.write_bytes(invalid)
            check(f'{arch}: optional-header bounds', 'data directories exceed optional header')
            provider.write_bytes(original)
        check('all temporary negative cases restored')

        env = {key: value for key, value in os.environ.items()
               if key not in ('FLAGON_APP_PATH', 'FLAGON_RUNTIME_CONTENTS')}
        run([sys.executable, VERIFY], env=dict(env, FLAGON_APP_PATH=str(app)))
        run([sys.executable, VERIFY], env=dict(env, FLAGON_APP_PATH=str(work / 'absent'),
                                             FLAGON_RUNTIME_CONTENTS=str(contents)))
        run([sys.executable, VERIFY, '--runtime-contents', contents],
            env=dict(env, FLAGON_RUNTIME_CONTENTS=str(work / 'absent')))
        cases += 3
        print('PASS app-path, runtime-path and explicit-argument precedence')
    print(f'{cases} PE dependency guard checks passed; no PE code executed')


if __name__ == '__main__':
    main()
