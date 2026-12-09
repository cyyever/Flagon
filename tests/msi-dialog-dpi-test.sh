#!/bin/bash
# Real MSI UI preview geometry; all registry writes are in fresh private prefixes.
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"
python3 - "$PROJECT_DIR" "$FLAGON_RUNTIME_CONTENTS" "$FLAGON_WINE" "$FLAGON_WINESERVER" "$(flagon_llvm_mingw_dir)" "$@" <<'PY'
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile

root, contents, wine, server, tools = map(Path, sys.argv[1:6])
parser = argparse.ArgumentParser(description='MSI preview geometry at 96/192/288 DPI, both PE architectures')
parser.add_argument('--case-dir', type=Path)
args = parser.parse_args(sys.argv[6:])
case = args.case_dir.resolve() if args.case_dir else Path(tempfile.mkdtemp(prefix='flagon-msi-dpi-'))
if args.case_dir:
    case.mkdir(parents=True, exist_ok=False)
source = root / 'tests/msi-dialog-dpi-test.c'
digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
manifest = plistlib.loads((contents / 'Resources/RuntimeManifest.plist').read_bytes())
report = {'runtime_manifest': manifest, 'runtime_contents': str(contents),
          'source_sha256': digest(source), 'cases': [], 'prefixes': []}
report['runtime_msi_sha256'] = {
    abi: digest(contents / 'Resources/Wine' / arch / 'msi.dll')
    for abi, arch in [('x64', 'x86_64-windows'), ('x86', 'i386-windows')]
}

def save():
    (case / 'result.json').write_text(json.dumps(report, indent=2) + '\n')

def run(command, env, log, timeout=60):
    with log.open('w') as stream:
        process = subprocess.Popen([str(x) for x in command], env=env, stdout=stream,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=timeout)
            return {'exit_code': code, 'timeout': False}
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            return {'exit_code': process.returncode, 'timeout': True}

binaries = {}
for abi, compiler in [('x64', 'x86_64-w64-mingw32-clang'), ('x86', 'i686-w64-mingw32-clang')]:
    executable = case / f'msi-layout-{abi}.exe'
    command = [tools / compiler, '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-municode',
               source, '-o', executable, '-lmsi', '-luser32', '-lgdi32']
    subprocess.run([str(x) for x in command], check=True)
    binaries[abi] = {'path': str(executable), 'sha256': digest(executable),
                     'compile_command': [str(x) for x in command]}
report['binaries'] = binaries
save()
for dpi in (96, 192, 288):
    prefix = case / f'prefix-{dpi}'
    assert not prefix.exists()
    env = {key: value for key, value in os.environ.items()
           if key in ('HOME', 'USER', 'LOGNAME', 'TMPDIR', 'LANG', 'LC_ALL')}
    env.update(PATH='/usr/bin:/bin:/usr/sbin:/sbin', WINEPREFIX=str(prefix), WINESERVER=str(server),
               WINEDEBUG='+loaddll', ROSETTA_ADVERTISE_AVX='1')
    state = {'dpi': dpi, 'path': str(prefix), 'cleanup': None}
    report['prefixes'].append(state)
    try:
        init_env = dict(env, WINEDLLOVERRIDES='mscoree,mshtml=')
        state['initialize'] = run([wine, 'wineboot.exe', '-u'], init_env, case / f'{dpi}-init.log', 120)
        if state['initialize']['exit_code'] or state['initialize']['timeout']:
            raise RuntimeError(f'Cannot initialize private {dpi} DPI prefix')
        state['configure'] = run([wine, 'reg.exe', 'add', r'HKCU\Control Panel\Desktop',
                                   '/v', 'LogPixels', '/t', 'REG_DWORD', '/d', str(dpi), '/f'],
                                  env, case / f'{dpi}-configure.log')
        if state['configure']['exit_code'] or state['configure']['timeout']:
            raise RuntimeError(f'Cannot configure private {dpi} DPI prefix')
        state['restart_k'] = run([server, '-k'], env, case / f'{dpi}-restart-k.log', 15)
        state['restart_w'] = run([server, '-w'], env, case / f'{dpi}-restart-w.log', 20)
        if state['restart_w']['exit_code'] or state['restart_w']['timeout']:
            raise RuntimeError('Private server failed to stop after DPI configuration')
        for abi, binary in binaries.items():
            log = case / f'{dpi}-{abi}.log'
            result = run([wine, binary['path'], str(dpi)], env, log, 90)
            text = log.read_text(errors='replace')
            result.update(dpi=dpi, abi=abi, executable_sha256=binary['sha256'], log=str(log),
                          msi_loads=[line for line in text.splitlines() if 'trace:loaddll:' in line and 'msi.dll' in line.lower()])
            prefix_msi = prefix / 'drive_c/windows' / ('system32' if abi == 'x64' else 'syswow64') / 'msi.dll'
            result['prefix_msi_sha256'] = digest(prefix_msi)
            result['runtime_msi_sha256'] = report['runtime_msi_sha256'][abi]
            result['msi_hash_matches_runtime'] = result['prefix_msi_sha256'] == result['runtime_msi_sha256']
            result['pass'] = (result['exit_code'] == 0 and not result['timeout'] and
                              f'MSI_LAYOUT_RESULT dpi={dpi} failures=0' in text and bool(result['msi_loads']) and
                              result['msi_hash_matches_runtime'])
            report['cases'].append(result)
            print(f"{'PASS' if result['pass'] else 'FAIL'} {dpi} DPI {abi}", flush=True)
            save()
    finally:
        stop = run([server, '-k'], env, case / f'{dpi}-cleanup-k.log', 15)
        wait = run([server, '-w'], env, case / f'{dpi}-cleanup-w.log', 20)
        state['cleanup'] = {'kill': stop, 'wait': wait, 'prefix_removed': False}
        if wait['exit_code'] == 0 and not wait['timeout']:
            if prefix.exists():
                assert prefix.parent == case and not prefix.is_symlink()
                shutil.rmtree(prefix)
            state['cleanup']['prefix_removed'] = True
        save()
        if not state['cleanup']['prefix_removed']:
            raise RuntimeError(f'Private server still active; preserved {prefix}')
report['runtime_manifest_unchanged'] = manifest == plistlib.loads((contents / 'Resources/RuntimeManifest.plist').read_bytes())
report['runtime_msi_unchanged'] = all(
    digest(contents / 'Resources/Wine' / arch / 'msi.dll') == report['runtime_msi_sha256'][abi]
    for abi, arch in [('x64', 'x86_64-windows'), ('x86', 'i386-windows')]
)
report['pass'] = (len(report['cases']) == 6 and all(item['pass'] for item in report['cases']) and
                  report['runtime_manifest_unchanged'] and report['runtime_msi_unchanged'])
save()
print(case / 'result.json')
raise SystemExit(not report['pass'])
PY
