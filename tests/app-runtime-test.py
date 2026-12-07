#!/usr/bin/env python3
"""Exercise the GUI's actual Swift runtime resolver against incomplete bundles."""

import argparse
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--swiftc', required=True)
    parser.add_argument('--sdk', required=True)
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    files = [
        'MacOS/wine', 'Helpers/wineserver', 'Frameworks/ntdll.so', 'Frameworks/win32u.so',
        'Resources/Wine/i386-windows/ntdll.dll', 'Resources/Wine/x86_64-windows/ntdll.dll',
        'Frameworks/libvulkan_kosmickrisp.dylib',
    ]
    with tempfile.TemporaryDirectory(prefix='flagon-runtime-test-') as temporary:
        work = Path(temporary)
        probe = work / 'Probe.swift'
        probe.write_text('''import Foundation
@main struct Probe {
    static func main() {
        do {
            let runtime = try WineRuntime(contentsURL: URL(fileURLWithPath: CommandLine.arguments[1]))
            print(runtime.manifest.runtimeID)
        } catch { exit(1) }
    }
}
''')
        binary = work / 'probe'
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(binary),
            str(repo / 'Flagon/Core/SemanticVersion.swift'),
            str(repo / 'Flagon/Core/Extensions/Bundle+Extensions.swift'),
            str(repo / 'Flagon/Core/Wine/WineRuntime.swift'), str(probe),
        ], check=True)
        contents = work / 'Game.app/Contents'
        for name in files:
            path = contents / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'fixture payload')
        for name in files[:2]:
            (contents / name).chmod(0o755)
        manifest_path = contents / 'Resources/RuntimeManifest.plist'
        manifest = {
            'schema': 1,
            'wineVersion': {'major': 11, 'minor': 0, 'patch': 0, 'preRelease': '', 'build': ''},
            'entrypoints': {'wine': 'MacOS/wine', 'wineserver': 'Helpers/wineserver'},
            'components': {name: 'a' * 40 for name in ('wine', 'mullion', 'dxvk', 'kosmickrisp')},
            'runtimeID': 'b' * 64, 'buildType': 'Release',
        }
        manifest_path.write_bytes(plistlib.dumps(manifest))
        icd = contents / 'Resources/vulkan/icd.d/kosmickrisp.json'
        icd.parent.mkdir(parents=True)
        icd.write_text(json.dumps({'ICD': {'library_path': '../../../Frameworks/libvulkan_kosmickrisp.dylib'}}))
        cases = 0

        def check(name, available):
            nonlocal cases
            result = subprocess.run([str(binary), str(contents)], capture_output=True, text=True)
            assert (result.returncode == 0) == available, f'{name}: unexpected result {result.returncode}'
            if available:
                assert result.stdout.strip() == manifest['runtimeID']
            cases += 1
            print(f'PASS {name}')

        check('complete runtime', True)
        for name in files + ['Resources/RuntimeManifest.plist', 'Resources/vulkan/icd.d/kosmickrisp.json']:
            path = contents / name
            backup = path.with_suffix(path.suffix + '.saved')
            path.rename(backup)
            check(f'missing {name}', False)
            backup.rename(path)
        for name in files[:2]:
            path = contents / name
            path.chmod(0o644)
            check(f'non-executable {name}', False)
            path.chmod(0o755)
        for schema in (0, 2):
            manifest_path.write_bytes(plistlib.dumps(dict(manifest, schema=schema)))
            check(f'unsupported schema {schema}', False)
        manifest_path.write_bytes(plistlib.dumps(dict(manifest, entrypoints={
            'wine': '../outside', 'wineserver': 'Helpers/wineserver',
        })))
        check('escaping entrypoint', False)
        manifest_path.write_bytes(plistlib.dumps(manifest))
        outside = work / 'outside'
        outside.write_bytes(b'outside payload')
        outside.chmod(0o755)
        for name in ('MacOS/wine', 'Frameworks/ntdll.so', 'Resources/RuntimeManifest.plist'):
            path = contents / name
            backup = path.with_suffix(path.suffix + '.saved')
            path.rename(backup)
            path.symlink_to(outside)
            check(f'escaping symlink {name}', False)
            path.unlink()
            backup.rename(path)
        original_icd = icd.read_bytes()
        for library in (str(outside), '../../../../../../outside', '../../../Frameworks/ntdll.so'):
            icd.write_text(json.dumps({'ICD': {'library_path': library}}))
            check(f'invalid ICD {library}', False)
        icd.write_bytes(original_icd)
        empty = contents / 'Frameworks/ntdll.so'
        original = empty.read_bytes()
        empty.write_bytes(b'')
        check('empty native module', False)
        empty.write_bytes(original)
        moved = work / 'with spaces/Game.app'
        moved.parent.mkdir()
        shutil.move(contents.parent, moved)
        contents = moved / 'Contents'
        check('moved bundle with spaces', True)
        print(f'{cases} runtime readiness checks passed')


if __name__ == '__main__':
    main()
