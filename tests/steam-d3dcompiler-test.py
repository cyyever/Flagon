#!/usr/bin/env python3
"""Exercise the Steam compiler cache with synthetic PE/ZIP bytes and no network."""

import hashlib
import importlib.util
import io
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

sys.dont_write_bytecode = True
REPO = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('fetch_steam_compiler',
                                            REPO / 'cmake/scripts/FetchSteamCompiler.py')
FETCH = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(FETCH)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def pe(machine=0x8664):
    data = bytearray(256)
    data[:2] = b'MZ'
    struct.pack_into('<I', data, 60, 128)
    data[128:132] = b'PE\0\0'
    struct.pack_into('<H', data, 132, machine)
    return bytes(data)


class SteamCompilerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='flagon-steam-compiler-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.downloads = self.root / 'downloads'
        self.output = self.root / 'output'
        self.member = 'bin/cef/cef.win64/d3dcompiler_47.dll'
        self.dll = pe()
        self.archive = self.make_zip(self.dll)
        self.package = {
            'architecture': 'x86_64-windows', 'machine': 0x8664,
            'archiveURL': 'https://media.steampowered.com/client/fixture.zip.pinned',
            'archiveSHA256': digest(self.archive), 'member': self.member,
            'dllSHA256': digest(self.dll),
        }
        self.destination = self.output / 'x86_64-windows/d3dcompiler_47.dll'
        self.cached_archive = self.downloads / 'fixture.zip.pinned'
        self.network = mock.patch.object(FETCH.subprocess, 'run', side_effect=self.curl)
        self.curl_mock = self.network.start()
        self.addCleanup(self.network.stop)

    def make_zip(self, dll, extras=None):
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as archive:
            archive.writestr(self.member, dll)
            for name, data in (extras or {}).items():
                archive.writestr(name, data)
        return output.getvalue()

    def curl(self, arguments, **kwargs):
        self.assertEqual(arguments[0], 'curl')
        self.assertEqual(arguments[-1], self.package['archiveURL'])
        self.assertEqual(arguments[arguments.index('--proto') + 1], '=https')
        self.assertEqual(arguments[arguments.index('--proto-redir') + 1], '=https')
        self.assertTrue(kwargs['check'])
        Path(arguments[arguments.index('--output') + 1]).write_bytes(self.archive)
        return subprocess.CompletedProcess(arguments, 0)

    def fetch(self):
        FETCH.fetch_package(self.package, self.downloads, self.output)

    def existing_output(self):
        self.destination.parent.mkdir(parents=True)
        self.destination.write_bytes(b'old working output')
        return self.destination.read_bytes(), self.destination.stat().st_mtime_ns

    def assert_output(self, state):
        self.assertEqual((self.destination.read_bytes(), self.destination.stat().st_mtime_ns), state)

    def test_exact_member_only_and_both_architectures(self):
        for machine, architecture in ((0x14c, 'i386-windows'), (0x8664, 'x86_64-windows')):
            with self.subTest(architecture=architecture):
                self.dll = pe(machine)
                self.archive = self.make_zip(self.dll, {
                    '../../escaped.txt': b'escape', '/absolute.txt': b'absolute',
                    'unrelated/large.txt': b'unrelated payload',
                })
                self.package.update(machine=machine, architecture=architecture,
                                    archiveSHA256=digest(self.archive), dllSHA256=digest(self.dll))
                self.fetch()
                target = self.output / architecture / 'd3dcompiler_47.dll'
                self.assertEqual(target.read_bytes(), self.dll)
        self.assertEqual({path.relative_to(self.output).as_posix() for path in self.output.rglob('*')
                          if path.is_file()},
                         {'i386-windows/d3dcompiler_47.dll', 'x86_64-windows/d3dcompiler_47.dll'})
        self.assertFalse((self.root / 'escaped.txt').exists())
        self.assertFalse((self.downloads / 'unrelated').exists())

    def test_verified_output_needs_no_network_or_archive(self):
        self.fetch()
        state = (self.destination.read_bytes(), self.destination.stat().st_mtime_ns)
        self.cached_archive.unlink()
        self.curl_mock.reset_mock()
        self.fetch()
        self.curl_mock.assert_not_called()
        self.assert_output(state)

    def test_corrupt_output_recovers_from_verified_archive_offline(self):
        self.fetch()
        self.destination.write_bytes(b'damaged')
        self.curl_mock.reset_mock()
        self.fetch()
        self.curl_mock.assert_not_called()
        self.assertEqual(self.destination.read_bytes(), self.dll)

    def test_hot_cache_still_checks_manifest_architecture_and_source(self):
        self.fetch()
        self.curl_mock.reset_mock()
        self.package['machine'] = 0x14c
        with self.assertRaisesRegex(ValueError, 'Wrong PE architecture'):
            self.fetch()
        self.package['machine'] = 0x8664
        self.package['archiveURL'] = 'https://example.invalid/compiler.zip'
        with self.assertRaisesRegex(ValueError, 'official Steam HTTPS'):
            self.fetch()
        self.curl_mock.assert_not_called()

    def test_corrupt_archive_is_replaced_after_successful_download(self):
        self.downloads.mkdir()
        self.cached_archive.write_bytes(b'damaged cache')
        self.fetch()
        self.assertEqual(self.cached_archive.read_bytes(), self.archive)
        self.assertEqual(self.destination.read_bytes(), self.dll)
        self.curl_mock.assert_called_once()

    def test_bad_archive_hash_preserves_old_output_and_cache(self):
        state = self.existing_output()
        self.downloads.mkdir()
        self.cached_archive.write_bytes(b'old archive')
        self.archive = b'invalid response'
        with self.assertRaisesRegex(ValueError, 'package hash mismatch'):
            self.fetch()
        self.assert_output(state)
        self.assertEqual(self.cached_archive.read_bytes(), b'old archive')
        self.assertEqual(list(self.downloads.iterdir()), [self.cached_archive])

    def test_network_failure_cleans_partial_download_and_preserves_output(self):
        state = self.existing_output()
        self.downloads.mkdir()
        self.cached_archive.write_bytes(b'old archive')
        def disconnected(arguments, **_kwargs):
            Path(arguments[arguments.index('--output') + 1]).write_bytes(b'partial')
            raise subprocess.CalledProcessError(6, arguments)
        self.curl_mock.side_effect = disconnected
        with self.assertRaises(subprocess.CalledProcessError):
            self.fetch()
        self.assert_output(state)
        self.assertEqual(self.cached_archive.read_bytes(), b'old archive')
        self.assertEqual(list(self.downloads.iterdir()), [self.cached_archive])

    def test_dll_hash_rejection_preserves_output(self):
        state = self.existing_output()
        self.package['dllSHA256'] = '0' * 64
        with self.assertRaisesRegex(ValueError, 'D3DCompiler hash mismatch'):
            self.fetch()
        self.assert_output(state)

    def test_architecture_rejection_preserves_output(self):
        state = self.existing_output()
        self.package['machine'] = 0x14c
        with self.assertRaisesRegex(ValueError, 'Wrong PE architecture'):
            self.fetch()
        self.assert_output(state)

    def test_builtin_and_malformed_pe_rejected_after_hash_matches(self):
        malformed = bytearray(self.dll)
        struct.pack_into('<I', malformed, 60, 0xfffffff0)
        builtin = bytearray(self.dll)
        builtin[64:80] = b'Wine builtin DLL'
        for data in (b'MZ', bytes(malformed), bytes(builtin)):
            with self.subTest(data=data[:80]):
                self.package['dllSHA256'] = digest(data)
                with self.assertRaises(ValueError):
                    FETCH.validate_dll(data, self.package)

    def test_missing_member_preserves_output(self):
        state = self.existing_output()
        self.package['member'] = 'missing.dll'
        with self.assertRaises(KeyError):
            self.fetch()
        self.assert_output(state)

    def test_unofficial_url_rejected_without_network(self):
        for url in ('http://media.steampowered.com/client/file',
                    'https://media.steampowered.com.attacker.invalid/file',
                    'https://attacker.invalid/file'):
            with self.subTest(url=url):
                self.package['archiveURL'] = url
                with self.assertRaisesRegex(ValueError, 'official Steam HTTPS'):
                    self.fetch()
        self.curl_mock.assert_not_called()

    def test_symlink_output_replaced_without_changing_target(self):
        external = self.root / 'external.dll'
        external.write_bytes(self.dll)
        self.destination.parent.mkdir(parents=True)
        self.destination.symlink_to(external)
        self.fetch()
        self.assertFalse(self.destination.is_symlink())
        self.assertEqual(external.read_bytes(), self.dll)
        self.curl_mock.assert_called_once()

    def test_failed_output_replace_preserves_old_file_and_cleans_temporary(self):
        state = self.existing_output()
        replace = Path.replace
        def cannot_replace(source, target):
            if target == self.destination:
                raise OSError('simulated unavailable output')
            return replace(source, target)
        with mock.patch.object(Path, 'replace', cannot_replace):
            with self.assertRaisesRegex(OSError, 'simulated unavailable'):
                self.fetch()
        self.assert_output(state)
        self.assertEqual(list(self.destination.parent.iterdir()), [self.destination])


if __name__ == '__main__':
    unittest.main(verbosity=2)
