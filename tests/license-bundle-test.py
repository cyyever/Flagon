#!/usr/bin/env python3
"""Check notice provenance, source revisions, and stable generated output in a temporary repo."""

import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
REPO = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('collect_licenses', REPO / 'Flagon/cmake/CollectLicenses.py')
COLLECT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(COLLECT)


class LicenseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='flagon-licenses-test-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / 'source'
        self.root.mkdir()
        self.output = Path(temporary.name) / 'output'
        self.call_git(self.root, 'init', '-q')
        self.write('LICENSE', 'Exact project license\n')
        self.write('COPYING.NOTICE', 'Project notice\n')
        self.write('licenses/README.txt', 'Collection scope\n')
        self.compiler = {'component': 'External binary', 'packages': [{'dllSHA256': 'pinned-digest'}]}
        self.write('cmake/SteamD3DCompiler.json', json.dumps(self.compiler))
        self.write('licenses/D3DCompiler-NOTICE.txt', 'External binary provenance notice\n')
        self.write('component/LICENSE', 'Exact upstream license\n')
        self.write('component/code.c', '/* Copyright 2026 Example\n * License terms kept intact.\n */\nint value;\n')
        self.write('cmake/Dependencies.cmake', 'set(_EXAMPLE_VER "1.0")\nset(_EXAMPLE_SHA "abc")\n'
                   'ExternalProject_Add(ep_ffmpeg\n GIT_TAG "test-tag"\n)\n')
        self.snapshot = {'component': 'Example-download', 'version': '1.0', 'versionVariable': 'EXAMPLE_VER',
                         'digestVariable': 'EXAMPLE_SHA', 'archiveSHA256': 'abc',
                         'files': {'COPYING': hashlib.sha256(b'Upstream terms\n').hexdigest()}}
        self.write('licenses/third-party/Example-download/COPYING', 'Upstream terms\n')
        self.write('licenses/third-party/SOURCES.json', json.dumps([self.snapshot]))
        self.ffmpeg = self.root / 'vendor/ffmpeg'
        self.ffmpeg.mkdir(parents=True)
        self.call_git(self.ffmpeg, 'init', '-q')
        (self.ffmpeg / 'source').write_text('external source')
        self.commit(self.ffmpeg)
        self.write('.gitignore', 'vendor/ffmpeg/\n')
        self.commit(self.root)
        root_patch = mock.patch.object(COLLECT, 'ROOT', self.root)
        components_patch = mock.patch.object(COLLECT, 'COMPONENTS', {'Example': ('component', ['LICENSE'])})
        root_patch.start()
        components_patch.start()
        self.addCleanup(root_patch.stop)
        self.addCleanup(components_patch.stop)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    @staticmethod
    def call_git(directory, *args):
        return subprocess.check_output(['git', '-C', str(directory), *args], text=True,
                                       stderr=subprocess.DEVNULL).strip()

    def commit(self, directory):
        self.call_git(directory, 'add', '.')
        self.call_git(directory, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                      'commit', '-qm', 'fixture')

    def test_exact_notices_and_stable_output(self):
        COLLECT.collect(self.output)
        self.assertEqual((self.output / 'Licenses/Flagon/LICENSE').read_bytes(),
                         (self.root / 'LICENSE').read_bytes())
        self.assertEqual((self.output / 'Licenses/Example/LICENSE').read_text(), 'Exact upstream license\n')
        notices = (self.output / 'Licenses/Example/SOURCE-NOTICES.txt').read_text()
        self.assertIn('Copyright 2026 Example\n * License terms kept intact.', notices)
        versions = json.loads((self.output / 'SourceVersions.json').read_text())
        self.assertEqual(versions['project']['revision'], self.call_git(self.root, 'rev-parse', 'HEAD'))
        self.assertEqual(versions['externalGitSources'][0]['ref'], 'test-tag')
        self.assertEqual(versions['externalBinaries'], [self.compiler])
        self.assertEqual(json.loads((self.output / 'Licenses/D3DCompiler/PROVENANCE.json').read_text()),
                         self.compiler)
        self.assertEqual((self.output / 'Licenses/D3DCompiler/NOTICE.txt').read_text(),
                         'External binary provenance notice\n')
        times = {path: path.stat().st_mtime_ns for path in self.output.rglob('*') if path.is_file()}
        COLLECT.collect(self.output)
        self.assertTrue(all(path.stat().st_mtime_ns == time for path, time in times.items()))

    def test_outdated_snapshot_rejected(self):
        self.snapshot['version'] = '0.9'
        self.write('licenses/third-party/SOURCES.json', json.dumps([self.snapshot]))
        with self.assertRaisesRegex(ValueError, 'outdated notices'):
            COLLECT.collect(self.output)

    def assert_uncached_equivalent(self):
        reference = self.output.with_name('uncached')
        COLLECT.collect(reference, use_cache=False)
        def contents(directory):
            return {path.relative_to(directory): path.read_bytes()
                    for path in directory.rglob('*') if path.is_file()}
        self.assertEqual(contents(self.output), contents(reference))

    def test_notice_cache_reuses_parsing_without_changing_output(self):
        COLLECT.collect(self.output)
        with mock.patch.object(COLLECT, 'notice_blocks', wraps=COLLECT.notice_blocks) as parse:
            COLLECT.collect(self.output)
            parse.assert_not_called()
        self.assert_uncached_equivalent()

    def test_notice_cache_reads_dirty_bytes_even_with_unchanged_mtime(self):
        COLLECT.collect(self.output)
        path = self.root / 'component/code.c'
        original_time = path.stat()
        path.write_text(path.read_text().replace('2026', '2027'))
        os.utime(path, ns=(original_time.st_atime_ns, original_time.st_mtime_ns))
        COLLECT.collect(self.output)
        self.assertIn('Copyright 2027 Example',
                      (self.output / 'Licenses/Example/SOURCE-NOTICES.txt').read_text())
        versions = json.loads((self.output / 'SourceVersions.json').read_text())
        self.assertTrue(versions['project']['modified'])
        self.assert_uncached_equivalent()
        self.commit(self.root)
        COLLECT.collect(self.output)
        versions = json.loads((self.output / 'SourceVersions.json').read_text())
        self.assertEqual(versions['project']['revision'], self.call_git(self.root, 'rev-parse', 'HEAD'))
        self.assertFalse(versions['project']['modified'])

    def test_notice_cache_tracks_additions_deletions_and_scope_changes(self):
        COLLECT.collect(self.output)
        self.write('component/extra.c', '/* Copyright Additional Holder */\n')
        self.call_git(self.root, 'add', 'component/extra.c')
        COLLECT.collect(self.output)
        notices = self.output / 'Licenses/Example/SOURCE-NOTICES.txt'
        self.assertIn('Additional Holder', notices.read_text())
        self.assert_uncached_equivalent()
        with mock.patch.object(COLLECT, 'SOURCE_SCOPES', {'Example': ('code.c',)}):
            COLLECT.collect(self.output)
            self.assertNotIn('Additional Holder', notices.read_text())
            self.assert_uncached_equivalent()
        (self.root / 'component/code.c').unlink()
        COLLECT.collect(self.output)
        self.assertIn('Additional Holder', notices.read_text())
        self.assertNotIn('Copyright 2026 Example', notices.read_text())
        self.assert_uncached_equivalent()
        self.call_git(self.root, 'rm', '-f', 'component/extra.c')
        COLLECT.collect(self.output)
        self.assertFalse(notices.exists())
        self.assert_uncached_equivalent()

    def test_notice_cache_invalidates_parser_version_and_regex(self):
        COLLECT.collect(self.output)
        with mock.patch.object(COLLECT, 'NOTICE_PARSER_VERSION', COLLECT.NOTICE_PARSER_VERSION + 1):
            with mock.patch.object(COLLECT, 'notice_blocks', wraps=COLLECT.notice_blocks) as parse:
                COLLECT.collect(self.output)
                self.assertGreater(parse.call_count, 0)
            self.assert_uncached_equivalent()
        # A rule change must invalidate even if its version was not also bumped.
        with mock.patch.object(COLLECT, 'LEGAL', COLLECT.re.compile('not-present')):
            COLLECT.collect(self.output)
            self.assertFalse((self.output / 'Licenses/Example/SOURCE-NOTICES.txt').exists())
            self.assert_uncached_equivalent()

    def test_damaged_notice_cache_is_rebuilt(self):
        COLLECT.collect(self.output)
        cache = self.output.with_name(self.output.name + '.notice-cache.json')
        valid = json.loads(cache.read_text())
        bad_blocks = json.loads(cache.read_text())
        next(iter(bad_blocks['entries'].values()))['blocks'] = []
        for damaged in (b'{truncated', b'[]', b'\xff',
                        COLLECT.json_bytes(bad_blocks),
                        COLLECT.json_bytes({'parser': valid['parser'], 'entries': []})):
            with self.subTest(damaged=damaged[:80]):
                cache.write_bytes(damaged)
                COLLECT.collect(self.output)
                self.assert_uncached_equivalent()
                self.assertEqual(json.loads(cache.read_text()), valid)

    def test_modified_snapshot_rejected(self):
        self.write('licenses/third-party/Example-download/COPYING', 'changed terms')
        with self.assertRaisesRegex(ValueError, 'snapshot changed'):
            COLLECT.collect(self.output)

    def test_gitlink_and_checked_out_revision_are_separate(self):
        module = self.root / 'vendor/module'
        module.mkdir()
        self.call_git(module, 'init', '-q')
        (module / 'source').write_text('one')
        self.commit(module)
        pinned = self.call_git(module, 'rev-parse', 'HEAD')
        self.write('.gitmodules', '[submodule "module"]\n path = vendor/module\n url = https://example.invalid/module.git\n')
        self.call_git(self.root, 'update-index', '--add', '--cacheinfo', f'160000,{pinned},vendor/module')
        self.commit(self.root)
        (module / 'source').write_text('two')
        self.commit(module)
        COLLECT.collect(self.output)
        entry = json.loads((self.output / 'SourceVersions.json').read_text())['submodules'][0]
        self.assertEqual(entry['recordedRevision'], pinned)
        self.assertEqual(entry['revision'], self.call_git(module, 'rev-parse', 'HEAD'))
        self.assertNotEqual(entry['recordedRevision'], entry['revision'])

    def test_archive_refresh_keeps_license_variants_and_checks_digest(self):
        archive = self.root / 'build/downloads/example-1.0.tar.gz'
        archive.parent.mkdir(parents=True)
        with tarfile.open(archive, 'w:gz') as handle:
            for name in ('COPYINGv2', 'COPYING.LESSERv3', 'LICENSES/MIT.txt'):
                data = ('Exact text for ' + name).encode()
                member = tarfile.TarInfo('example-1.0/' + name)
                member.size = len(data)
                handle.addfile(member, io.BytesIO(data))
        checksum = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.write('cmake/Dependencies.cmake', f'set(_EXAMPLE_VER "1.0")\nset(_EXAMPLE_SHA "{checksum}")\n')
        archives = [('Example', 'EXAMPLE', 'example-{version}.tar.gz', 'https://example.invalid/{version}.tar.gz')]
        with mock.patch.object(COLLECT, 'ARCHIVES', archives):
            COLLECT.refresh_downloads()
            output = self.root / 'licenses/third-party/Example'
            self.assertEqual((output / 'COPYINGv2').read_text(), 'Exact text for COPYINGv2')
            self.assertEqual((output / 'LICENSES/MIT.txt').read_text(), 'Exact text for LICENSES/MIT.txt')
            archive.write_bytes(b'changed archive')
            with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                COLLECT.refresh_downloads()


if __name__ == '__main__':
    unittest.main(verbosity=2)
