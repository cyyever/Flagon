#!/usr/bin/env python3
"""Collect upstream license texts, notices, and a source index for Flagon.app."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[2]
PROJECT_URL = 'https://github.com/cyyever/Flagon'
SOURCE_SUFFIXES = {'.c', '.h', '.cpp', '.hpp', '.cc', '.cxx', '.m', '.mm', '.s', '.S', '.asm'}
COMMENT = re.compile(r'/\*.*?\*/|(?:^[ \t]*(?://|\#|;)[^\n]*\n)+', re.DOTALL | re.MULTILINE)
LEGAL = re.compile(r'copyright|SPDX-License-Identifier|permission is hereby granted', re.IGNORECASE)
NOTICE_NAME = re.compile(r'^(?:copying\w*|licen[cs]e|copyright|notice|authors)(?:[._-].*)?$', re.IGNORECASE)
NOTICE_PREFIX_BYTES = 32768
# Bump when notice_blocks decoding or extraction semantics change. Regex changes
# also invalidate the cache automatically, independently of repository revision.
NOTICE_PARSER_VERSION = 1

# Each component must have its anchor notice. Additional notices retain upstream paths.
COMPONENTS = {
    'Wine': ('vendor/proton-wine', ['LICENSE', 'COPYING.LIB', 'AUTHORS',
                                  'libs/**/LICENSE*', 'libs/**/COPYING*', 'libs/**/COPYRIGHT*', 'libs/**/AUTHORS*']),
    'Mullion': ('vendor/mullion', ['LICENSE', 'docs/licenses/*', 'src/util/dxvk.LICENSE',
                                 'src/airconv/bitcode/LICENSE.TXT']),
    'NVAPI-headers': ('vendor/mullion/external/nvapi', ['License.txt']),
    'spdlog': ('vendor/mullion/external/spdlog', ['LICENSE', 'include/spdlog/fmt/bundled/fmt.license.rst']),
    'Mullion-DirectX-headers': ('vendor/mullion/include/native/directx', ['COPYING.MinGW-w64.txt']),
    'DXVK': ('vendor/dxvk', ['LICENSE']),
    'DXBC-SPIRV': ('vendor/dxvk/subprojects/dxbc-spirv', ['LICENSE']),
    'libdisplay-info': ('vendor/dxvk/subprojects/libdisplay-info', ['LICENSE']),
    'DXVK-DirectX-headers': ('vendor/dxvk/include/native/directx', ['COPYING.MinGW-w64.txt']),
    'DXVK-SPIRV-headers': ('vendor/dxvk/include/spirv', ['LICENSE']),
    'DXVK-Vulkan-headers': ('vendor/dxvk/include/vulkan', ['LICENSE.md']),
    'DXVK-OpenVR-headers': ('vendor/dxvk/include/openvr', ['LICENSE']),
    'Mesa': ('vendor/mesa', ['docs/license.rst', 'licenses/**/*']),
    'SDL2': ('vendor/sdl2', ['LICENSE.txt', 'src/hidapi/LICENSE*', 'src/hidapi/AUTHORS.txt',
                           'src/video/yuv2rgb/LICENSE']),
    'curl': ('vendor/curl', ['COPYING']),
    'LLVM': ('vendor/llvm-project', ['LICENSE.TXT', 'llvm/LICENSE.TXT', 'libcxx/LICENSE.TXT',
                                   'libcxxabi/LICENSE.TXT', 'libunwind/LICENSE.TXT', 'compiler-rt/LICENSE.TXT',
                                   'llvm/lib/Support/COPYRIGHT.regex', 'llvm/lib/Support/BLAKE3/LICENSE',
                                   'llvm/include/llvm/Support/LICENSE.TXT']),
    'FFmpeg': ('vendor/ffmpeg', ['LICENSE.md', 'COPYING.*']),
    'Fonts': ('Flagon/Resources/Fonts', ['OFL.txt']),
}

SOURCE_SCOPES = {
    'LLVM': ('llvm/include/', 'llvm/lib/', 'libcxx/include/', 'libcxx/src/', 'libcxxabi/include/',
             'libcxxabi/src/', 'libunwind/include/', 'libunwind/src/', 'compiler-rt/lib/builtins/'),
}

# Archive digests and versions are read from the build definitions, not duplicated here.
ARCHIVES = [
    ('GMP', 'GMP', 'gmp-{version}.tar.xz', 'https://ftp.gnu.org/gnu/gmp/gmp-{version}.tar.xz'),
    ('Nettle', 'NETTLE', 'nettle-{version}.tar.gz', 'https://ftp.gnu.org/gnu/nettle/nettle-{version}.tar.gz'),
    ('libtasn1', 'LIBTASN1', 'libtasn1-{version}.tar.gz', 'https://ftp.gnu.org/gnu/libtasn1/libtasn1-{version}.tar.gz'),
    ('GnuTLS', 'GNUTLS', 'gnutls-{version}.tar.xz', 'https://www.gnupg.org/ftp/gcrypt/gnutls/v{minor}/gnutls-{version}.tar.xz'),
    ('FreeType', 'FREETYPE', 'freetype-{version}.tar.xz',
     'https://downloads.sourceforge.net/project/freetype/freetype2/{version}/freetype-{version}.tar.xz'),
    ('Vulkan-Headers', 'VULKAN_HEADERS', 'Vulkan-Headers-{version}.tar.gz',
     'https://codeload.github.com/KhronosGroup/Vulkan-Headers/tar.gz/refs/tags/{version}'),
    ('Vulkan-Loader', 'VULKAN_LOADER', 'Vulkan-Loader-{version}.tar.gz',
     'https://codeload.github.com/KhronosGroup/Vulkan-Loader/tar.gz/refs/tags/{version}'),
]


def git(directory: Path, *args: str) -> str:
    return subprocess.check_output(['git', '-C', str(directory), *args], text=True).strip()


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def json_bytes(value) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + '\n').encode()


def pins() -> dict:
    definitions = (ROOT / 'cmake/Dependencies.cmake').read_text()
    return dict(re.findall(r'set\(_([A-Z0-9_]+)\s+"([^"\n]+)"\)', definitions))


def notice_blocks(data: bytes) -> list[str]:
    # Keep upstream comment blocks intact, including wrapped copyright holders and terms.
    text = data.decode('utf-8', errors='replace')
    return [match.group(0) for match in COMMENT.finditer(text) if LEGAL.search(match.group(0))]


class NoticeCache:
    """Cache parsing only; always read current source bytes and rebuild file scope."""

    def __init__(self, path: Path | None):
        self.path = path
        self.parser = digest(json_bytes({'version': NOTICE_PARSER_VERSION,
                                        'prefixBytes': NOTICE_PREFIX_BYTES,
                                        'comment': [COMMENT.pattern, COMMENT.flags],
                                        'legal': [LEGAL.pattern, LEGAL.flags]}))
        self.entries = {}
        self.used = {}
        if path is not None:
            try:
                stored = json.loads(path.read_bytes())
                if (isinstance(stored, dict) and stored.get('parser') == self.parser
                        and isinstance(stored.get('entries'), dict)):
                    self.entries = stored['entries']
            except (OSError, ValueError):
                pass  # A missing or damaged optimization cache is rebuilt.

    def blocks(self, data: bytes) -> list[str]:
        key = digest(data)
        if key in self.used:
            return self.used[key]['blocks']
        entry = self.entries.get(key)
        blocks = entry.get('blocks') if isinstance(entry, dict) else None
        if (not isinstance(blocks, list) or not all(isinstance(block, str) for block in blocks)
                or entry.get('checksum') != digest(json_bytes(blocks))):
            blocks = notice_blocks(data)
            entry = {'blocks': blocks, 'checksum': digest(json_bytes(blocks))}
        self.used[key] = entry
        return blocks

    def save(self) -> None:
        if self.path is None:
            return
        # Keep cache data outside the distributed notices and drop unused entries.
        data = (json.dumps({'parser': self.parser, 'entries': self.used},
                           sort_keys=True, ensure_ascii=False, separators=(',', ':')) + '\n').encode()
        temporary = None
        try:
            if self.path.exists() and self.path.read_bytes() == data:
                return
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=self.path.parent, prefix=self.path.name + '.',
                                             delete=False) as handle:
                temporary = Path(handle.name)
                handle.write(data)
            os.replace(temporary, self.path)
        except OSError:
            pass  # Read-only caches must not prevent generating complete notices.
        finally:
            if temporary is not None:
                try:
                    temporary.unlink(missing_ok=True)
                except OSError:
                    pass


def notice_document(blocks: dict[str, list[str]]) -> bytes:
    text = ['Upstream source notices (paths identify their scope).',
            'This collection also covers optional source files not used by every build.\n']
    for block, names in sorted(blocks.items(), key=lambda item: item[1][0]):
        text.extend(['Sources: ' + ', '.join(sorted(names)), block, ''])
    return ('\n'.join(text) + '\n').encode()


def replace_tree(destination: Path, files: dict[str, bytes]) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    for name, data in files.items():
        path = destination / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists() or path.read_bytes() != data:
            path.write_bytes(data)
    # Only remove obsolete files in the script-owned output directory.
    for path in destination.rglob('*'):
        if path.is_file() and path.relative_to(destination).as_posix() not in files:
            path.unlink()


def refresh_downloads() -> None:
    variables = pins()
    output = {}
    sources = []
    for component, key, archive_template, url_template in ARCHIVES:
        version_key = 'VULKAN_VER' if key.startswith('VULKAN_') else key + '_VER'
        version, expected = variables[version_key], variables[key + '_SHA']
        substitutions = {'version': version, 'minor': version.rsplit('.', 1)[0]}
        archive_name = archive_template.format(**substitutions)
        archive = ROOT / 'build/downloads' / archive_name
        if digest(archive.read_bytes()) != expected:
            raise ValueError(f'Archive checksum mismatch: {archive}')
        component_files = {}
        blocks = {}
        with tarfile.open(archive) as source:
            for member in source:
                if not member.isfile() or '/' not in member.name:
                    continue
                relative = Path(member.name.split('/', 1)[1])
                if relative.is_absolute() or '..' in relative.parts:
                    raise ValueError(f'Unsafe archive member: {member.name}')
                legal_file = NOTICE_NAME.match(relative.name) or 'LICENSES' in relative.parts
                if component == 'FreeType' and relative.as_posix() in {
                    'docs/FTL.TXT', 'docs/GPLv2.TXT', 'src/bdf/README', 'src/pcf/README',
                }:
                    legal_file = True
                if legal_file:
                    component_files[relative.as_posix()] = source.extractfile(member).read()
                if relative.suffix in SOURCE_SUFFIXES:
                    for block in notice_blocks(source.extractfile(member).read(32768)):
                        blocks.setdefault(block, []).append(relative.as_posix())
        if not component_files:
            raise ValueError(f'No license files found in {archive}')
        component_files['SOURCE-NOTICES.txt'] = notice_document(blocks)
        for name, data in component_files.items():
            output[f'{component}/{name}'] = data
        sources.append({'component': component, 'version': version, 'versionVariable': version_key,
                        'digestVariable': key + '_SHA', 'archive': archive_name,
                        'archiveSHA256': expected, 'url': url_template.format(**substitutions),
                        'files': {name: digest(data) for name, data in component_files.items()}})
    output['SOURCES.json'] = json_bytes(sources)
    replace_tree(ROOT / 'licenses/third-party', output)
    print(f'Refreshed {len(sources)} pinned dependency notice snapshots ({len(output)} files)')


def source_versions(directory: Path | None = None, prefix: str = '') -> list[dict]:
    directory = ROOT if directory is None else directory
    result = []
    module_file = directory / '.gitmodules'
    if not module_file.exists():
        return result
    entries = git(directory, 'config', '--file', '.gitmodules', '--get-regexp', r'^submodule\..*\.path$')
    for line in entries.splitlines():
        key, relative = line.split(' ', 1)
        url = git(directory, 'config', '--file', '.gitmodules', '--get', key[:-4] + 'url')
        tree_entry = git(directory, 'ls-tree', 'HEAD', '--', relative).split()
        # Some upstream test trees retain stale .gitmodules entries without a gitlink.
        if not tree_entry or tree_entry[0] != '160000':
            continue
        recorded = tree_entry[2]
        path = directory / relative
        entry = {'path': prefix + relative, 'url': url, 'recordedRevision': recorded,
                 'initialized': (path / '.git').exists()}
        if entry['initialized']:
            entry['revision'] = git(path, 'rev-parse', 'HEAD')
            entry['modified'] = bool(git(path, 'status', '--porcelain', '--untracked-files=normal'))
            result.extend(source_versions(path, prefix + relative + '/'))
        result.append(entry)
    return sorted(result, key=lambda entry: entry['path'])


def collect(destination: Path, *, use_cache: bool = True) -> None:
    cache = NoticeCache(destination.with_name(destination.name + '.notice-cache.json') if use_cache else None)
    files = {'Licenses/Flagon/LICENSE': (ROOT / 'LICENSE').read_bytes(),
             'Licenses/Flagon/COPYING.NOTICE': (ROOT / 'COPYING.NOTICE').read_bytes(),
             'Licenses/README.txt': (ROOT / 'licenses/README.txt').read_bytes()}
    for component, (relative, patterns) in COMPONENTS.items():
        source = ROOT / relative
        if not list(source.glob(patterns[0])):
            raise ValueError(f'Missing required {component} notice: {source / patterns[0]}')
        for pattern in patterns:
            for path in sorted(source.glob(pattern)):
                if path.is_file():
                    files[f'Licenses/{component}/{path.relative_to(source).as_posix()}'] = path.read_bytes()
        blocks = {}
        # Git lists only source files, excluding generated build trees and cached artifacts.
        tracked = git(source, 'ls-files', '-z').split('\0')
        for name in tracked:
            path = source / name
            if (path.suffix not in SOURCE_SUFFIXES or not path.is_file()
                    or any(part in {'test', 'tests'} for part in path.parts)
                    or (component in SOURCE_SCOPES and not name.startswith(SOURCE_SCOPES[component]))):
                continue
            with path.open('rb') as handle:
                for block in cache.blocks(handle.read(NOTICE_PREFIX_BYTES)):
                    blocks.setdefault(block, []).append(name)
        if blocks:
            files[f'Licenses/{component}/SOURCE-NOTICES.txt'] = notice_document(blocks)

    variables = pins()
    snapshots = ROOT / 'licenses/third-party'
    dependencies = json.loads((snapshots / 'SOURCES.json').read_text())
    for dependency in dependencies:
        if (variables[dependency['versionVariable']] != dependency['version']
                or variables[dependency['digestVariable']] != dependency['archiveSHA256']):
            raise ValueError(f"Refresh outdated notices for {dependency['component']}")
        for name, expected in dependency['files'].items():
            data = (snapshots / dependency['component'] / name).read_bytes()
            if digest(data) != expected:
                raise ValueError(f"Notice snapshot changed: {dependency['component']}/{name}")
            files[f"Licenses/{dependency['component']}/{name}"] = data
    files['Licenses/DownloadedSources.json'] = json_bytes(dependencies)
    compiler = json.loads((ROOT / 'cmake/SteamD3DCompiler.json').read_text())
    files['Licenses/D3DCompiler/PROVENANCE.json'] = json_bytes(compiler)
    files['Licenses/D3DCompiler/NOTICE.txt'] = (
        ROOT / 'licenses/D3DCompiler-NOTICE.txt').read_bytes()
    revision = git(ROOT, 'rev-parse', 'HEAD')
    ffmpeg_ref = re.search(r'ExternalProject_Add\(ep_ffmpeg\s.*?GIT_TAG "([^"]+)"',
                          (ROOT / 'cmake/Dependencies.cmake').read_text(), re.DOTALL).group(1)
    metadata = {'project': {'url': PROJECT_URL, 'revision': revision,
                            'modified': bool(git(ROOT, 'status', '--porcelain', '--untracked-files=normal'))},
                'submodules': source_versions(),
                'externalGitSources': [{'path': 'vendor/ffmpeg', 'url': 'https://github.com/FFmpeg/FFmpeg',
                                        'ref': ffmpeg_ref, 'revision': git(ROOT / 'vendor/ffmpeg', 'rev-parse', 'HEAD'),
                                        'modified': bool(git(ROOT / 'vendor/ffmpeg', 'status', '--porcelain',
                                                             '--untracked-files=normal'))}],
                'downloadedDependencies': [{key: value for key, value in item.items() if key != 'files'}
                                           for item in dependencies],
                'externalBinaries': [compiler],
                'buildDefinitions': f'{PROJECT_URL}/blob/{revision}/cmake/Dependencies.cmake'}
    files['SourceVersions.json'] = json_bytes(metadata)
    source_text = f'''Flagon source code for this build
=================================

Project: {PROJECT_URL}
Revision: {revision}
Local modifications: {metadata['project']['modified']}

SourceVersions.json records full revisions, submodule URLs and gitlink pins,
actual checked-out revisions, modification status, and downloaded archive hashes.
A modified development build cannot be reproduced from its revision alone.

Obtain the project and its recorded submodules:
  git clone {PROJECT_URL}.git
  cd Flagon
  git checkout {revision}
  git submodule update --init --recursive

If an actual checked-out submodule revision differs from its recorded gitlink,
check out the recorded actual revision in that submodule as well. Local changes
must be supplied separately by the distributor. GitHub's automatic source ZIP
and tarball do not contain submodule contents.

Build prerequisites and instructions:
  {PROJECT_URL}/blob/{revision}/README.md
Pinned downloads, checksums and dependency configure options:
  {metadata['buildDefinitions']}
Compiler/bootstrap and Wine build definitions:
  {PROJECT_URL}/tree/{revision}/cmake
Wine/Mesa local patches:
  {PROJECT_URL}/tree/{revision}/patches
Font source revision and subset regeneration:
  {PROJECT_URL}/blob/{revision}/cmake/scripts/SubsetFonts.py

With Apple Command Line Tools and the prerequisites in README.md installed:
  cmake --preset default
  cmake --build build/cmake --target llvm-host
  cmake --preset default
  cmake --build build/cmake --target llvm-mingw x86-deps ffmpeg llvm-x86 host-curl
  cmake --build build/cmake --target app
The result is build/cmake/Flagon.app; install-app performs the optional installation.
Each dependency's build configuration is part of the checked-out build scripts.

This index is not a complete Corresponding Source archive or a written source
offer. Distributors must provide the matching source, local modifications, build
scripts, and any required relinking materials under the applicable licenses.
Do not treat an unmodified upstream archive as source for a modified binary.

License texts and notices are under Licenses/. Component/file licenses remain
authoritative; bundled upstream notices may also describe optional code that is
not enabled in this build. No claim of a completed legal audit is made here.
'''
    files['SOURCE-CODE.txt'] = source_text.encode()
    records = {name: digest(data) for name, data in sorted(files.items())}
    files['Licenses/INDEX.json'] = json_bytes(records)
    stamp = digest(json_bytes(records)) + '\n'
    files['licenses.stamp'] = stamp.encode()
    replace_tree(destination, files)
    cache.save()
    print(f'Collected {len(records)} license/source files ({sum(map(len, files.values())):,} bytes)')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--refresh-downloads', action='store_true')
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    if args.refresh_downloads:
        refresh_downloads()
    elif args.output:
        collect(args.output)
    else:
        parser.error('specify --output or --refresh-downloads')


if __name__ == '__main__':
    main()
