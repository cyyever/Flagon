#!/usr/bin/env python3
"""Test installation transactions and real libproc busy detection in temporary directories."""

import importlib.util
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location('install_app', REPO / 'Flagon/cmake/InstallApp.py')
INSTALL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(INSTALL)


class InstallTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='flagon-install-test-')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.source = self.root / 'build/Flagon.app'
        self.source.mkdir(parents=True)
        (self.source / 'marker').write_text('new')
        self.destination = self.root / 'Applications/Flagon.app'
        self.legacy = self.root / 'Libraries/Wine'
        # Transaction tests isolate validation; the real bundle is verified separately at installation.
        self.validator = mock.patch.object(INSTALL, 'validate_bundle', return_value={'FlagonBuildSHA': 'test'})
        self.validator.start()
        self.addCleanup(self.validator.stop)

    def old_app(self):
        self.destination.mkdir(parents=True)
        (self.destination / 'marker').write_text('old')

    def assert_old_preserved(self):
        self.assertEqual((self.destination / 'marker').read_text(), 'old')
        self.assertEqual(list(self.destination.parent.glob('.Flagon.install-*.app')), [])

    def install(self):
        INSTALL.install(self.source, self.destination, self.legacy)

    def start_fixture(self, executable):
        executable.parent.mkdir(parents=True, exist_ok=True)
        # Preserve executable mode, but do not copy macOS system-file flags.
        shutil.copy('/bin/sleep', executable)
        # A relocated Apple platform signature is invalid; make the copied test binary local.
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(executable)],
                       check=True, capture_output=True)
        process = subprocess.Popen([str(executable), '60'])

        def stop():
            if process.poll() is None:
                process.terminate()
            process.wait(timeout=5)

        self.addCleanup(stop)
        for _ in range(50):
            self.assertIsNone(process.poll(), 'fixture process exited before libproc inspection')
            if (process.pid, executable.resolve()) in INSTALL.executable_paths():
                return process
            time.sleep(0.02)
        self.fail('libproc did not report the fixture executable')

    def test_initial_install(self):
        self.install()
        self.assertEqual((self.destination / 'marker').read_text(), 'new')

    def test_atomic_replacement(self):
        self.old_app()
        self.install()
        self.assertEqual((self.destination / 'marker').read_text(), 'new')
        self.assertEqual(list(self.destination.parent.glob('.Flagon.install-*.app')), [])

    def test_validation_failure_preserves_old(self):
        self.old_app()
        with mock.patch.object(INSTALL, 'validate_bundle', side_effect=INSTALL.InstallError('bad signature')):
            with self.assertRaises(INSTALL.InstallError):
                self.install()
        self.assert_old_preserved()

    def test_replace_failure_preserves_old(self):
        self.old_app()
        with mock.patch.object(INSTALL, 'atomic_replace', side_effect=INSTALL.InstallError('replace denied')):
            with self.assertRaises(INSTALL.InstallError):
                self.install()
        self.assert_old_preserved()

    def test_quit_failure_preserves_old(self):
        self.old_app()
        with mock.patch.object(INSTALL, 'quit_gui', side_effect=INSTALL.InstallError('quit refused')):
            with self.assertRaises(INSTALL.InstallError):
                self.install()
        self.assert_old_preserved()

    def test_busy_embedded_runtime(self):
        self.old_app()
        executable = self.destination / 'Contents/Helpers/Game.app/Contents/MacOS/wine'
        process = self.start_fixture(executable)
        self.assertIn((process.pid, executable), INSTALL.runtime_processes(self.destination, self.legacy))
        with self.assertRaisesRegex(INSTALL.InstallError, 'still running'):
            self.install()
        self.assert_old_preserved()

    def test_busy_legacy_runtime(self):
        self.old_app()
        self.start_fixture(self.legacy / 'bin/wineserver')
        with self.assertRaisesRegex(INSTALL.InstallError, 'still running'):
            self.install()
        self.assert_old_preserved()

    def test_similar_path_is_not_busy(self):
        self.old_app()
        self.start_fixture(self.destination / 'Contents/Helpers/Game.app-extra/Contents/MacOS/wine')
        self.assertEqual(INSTALL.runtime_processes(self.destination, self.legacy), [])

    def test_post_quit_runtime_check(self):
        self.old_app()
        with mock.patch.object(INSTALL, 'require_runtime_idle',
                               side_effect=[None, None, INSTALL.InstallError('runtime started')]):
            with self.assertRaisesRegex(INSTALL.InstallError, 'runtime started'):
                self.install()
        self.assert_old_preserved()


if __name__ == '__main__':
    unittest.main(verbosity=2)
