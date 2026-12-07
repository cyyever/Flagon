#!/usr/bin/env python3
"""Cache the exact native D3DCompiler DLLs from hash-pinned Steam packages."""

import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile
from urllib.parse import urlparse
import zipfile


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def matches(path, digest):
    return path.is_file() and not path.is_symlink() and sha256(path) == digest


def validate_dll(data, package):
    if hashlib.sha256(data).hexdigest() != package['dllSHA256']:
        raise ValueError(f"D3DCompiler hash mismatch: {package['architecture']}")
    if len(data) < 64 or data[:2] != b'MZ' or b'Wine builtin DLL' in data[:128]:
        raise ValueError('Expected an unmodified native Windows DLL')
    offset = struct.unpack_from('<I', data, 60)[0]
    if (offset + 6 > len(data) or data[offset:offset + 4] != b'PE\0\0'
            or struct.unpack_from('<H', data, offset + 4)[0] != package['machine']):
        raise ValueError(f"Wrong PE architecture: {package['architecture']}")


def atomic_write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(data)
            stream.close()
            temporary.chmod(0o644)
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def fetch_package(package, downloads, output):
    url = package['archiveURL']
    if urlparse(url).scheme != 'https' or urlparse(url).netloc != 'media.steampowered.com':
        raise ValueError('Expected an official Steam HTTPS package URL')
    destination = output / package['architecture'] / 'd3dcompiler_47.dll'
    if matches(destination, package['dllSHA256']):
        validate_dll(destination.read_bytes(), package)
        return
    downloads.mkdir(parents=True, exist_ok=True)
    archive = downloads / Path(urlparse(url).path).name
    if not matches(archive, package['archiveSHA256']):
        with tempfile.NamedTemporaryFile(dir=downloads, delete=False) as stream:
            temporary = Path(stream.name)
        try:
            print(f"Downloading Steam D3DCompiler ({package['architecture']})", flush=True)
            subprocess.run(['curl', '--fail', '--location', '--retry', '2',
                            '--connect-timeout', '30', '--max-time', '600',
                            '--proto', '=https', '--proto-redir', '=https',
                            '--output', str(temporary), url], check=True)
            if sha256(temporary) != package['archiveSHA256']:
                raise ValueError(f'Steam package hash mismatch: {archive.name}')
            temporary.replace(archive)
        finally:
            temporary.unlink(missing_ok=True)
    with zipfile.ZipFile(archive) as source:
        # Read only this member; never extract package paths into the filesystem.
        data = source.read(package['member'])
    validate_dll(data, package)
    atomic_write(destination, data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--downloads', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    manifest = Path(__file__).resolve().parents[1] / 'SteamD3DCompiler.json'
    packages = json.loads(manifest.read_text())['packages']
    for package in packages:
        fetch_package(package, args.downloads, args.output)
    print('Steam D3DCompiler 47: verified native i386 + x86_64 DLLs')


if __name__ == '__main__':
    main()
