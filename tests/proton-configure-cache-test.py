#!/usr/bin/env python3
"""Configuration-cache invalidation and failure recovery without building Wine."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("proton_configure_cache", REPO / "cmake/scripts/ProtonConfigureCache.py")
cache = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cache)


class ConfigureCacheTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="flagon configure ")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source, self.tree, self.build = [self.root / name for name in ("source", "sdk", "build")]
        for path in (self.source, self.tree, self.build):
            path.mkdir()
        for name in ("configure", "configure.ac", "aclocal.m4", "VERSION", "include/config.h.in",
                     "tools/config.guess", "tools/config.sub", "tools/makedep.c", "server/Makefile.in"):
            path = self.source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("original\n")
        self.header = self.tree / "header.h"
        self.header.write_text("version1\n")
        self.tools = self.root / "bin"
        self.tools.mkdir()
        self.tool = self.tools / "fakecc"
        self.tool.write_text("#!/bin/sh\nexit 0\n")
        self.tool.chmod(0o755)
        self.outputs = [self.build / name for name in ("Makefile", "config.status", "config.h")]
        code = "from pathlib import Path; p=Path('count'); p.write_text(str(int(p.read_text())+1) if p.exists() else '1'); "
        code += "; ".join(f"Path({p.name!r}).write_text('configured')" for p in self.outputs)
        self.command = [sys.executable, "-c", code]
        self.reset = [sys.executable, "-c", "from pathlib import Path; Path('reset').write_text('cleaned')"]
        self.stamp = self.build / "state.json"

    def run_cache(self):
        return cache.run_cached(self.source, [self.tree], str(self.tools), self.outputs, self.stamp,
                                self.build, self.command, tool_names=("fakecc",), reset_command=self.reset)

    def modify_preserving_time(self, path):
        times = path.stat()
        path.write_text(path.read_text().replace("original", "modified").replace("version1", "version2"))
        os.utime(path, ns=(times.st_atime_ns, times.st_mtime_ns))

    def test_hot_cache_and_no_raw_command_values(self):
        self.assertTrue(self.run_cache())
        state_time = self.stamp.stat().st_mtime_ns
        self.assertFalse(self.run_cache())
        self.assertEqual(self.stamp.stat().st_mtime_ns, state_time)
        self.assertEqual((self.build / "count").read_text(), "1")
        self.assertNotIn(self.command[-1], self.stamp.read_text())
        # Ordinary source content belongs to make, not configure.
        (self.source / "server/main.c").write_text("changed C implementation\n")
        self.assertFalse(self.run_cache())

    def test_regenerated_identical_sources_do_not_trigger_make_recheck(self):
        self.run_cache()
        outputs_time = min(path.stat().st_mtime_ns for path in self.outputs)
        future = outputs_time + 60_000_000_000
        for name in ("configure", "include/config.h.in", "server/Makefile.in"):
            os.utime(self.source / name, ns=(future, future))
        self.assertFalse(self.run_cache())
        for name in ("configure", "include/config.h.in", "server/Makefile.in"):
            self.assertLessEqual((self.source / name).stat().st_mtime_ns, outputs_time, name)
        self.assertEqual((self.build / "count").read_text(), "1")

    def test_config_and_makefile_graph_content(self):
        self.run_cache()
        for name in ("configure", "configure.ac", "aclocal.m4", "VERSION", "include/config.h.in", "server/Makefile.in"):
            self.modify_preserving_time(self.source / name)
            self.assertTrue(self.run_cache(), name)
            self.assertTrue((self.build / "reset").exists(), "templates can change compiler/linker flags")
        extra = self.source / "new/Makefile.in"
        extra.parent.mkdir()
        extra.write_text("new target\n")
        self.assertTrue(self.run_cache())
        extra.unlink()
        self.assertTrue(self.run_cache())
        macro = self.source / "new/helper.m4"
        macro.write_text("new macro\n")
        self.assertTrue(self.run_cache())
        macro.unlink()
        self.assertTrue(self.run_cache())

    def test_dependency_changes_reset_old_objects(self):
        self.run_cache()
        self.modify_preserving_time(self.header)
        self.assertTrue(self.run_cache())
        self.assertTrue((self.build / "reset").exists())
        extra = self.tree / "new.h"
        extra.write_text("addition\n")
        self.assertTrue(self.run_cache())
        extra.unlink()
        self.assertTrue(self.run_cache())

    def test_symlink_destination_and_content(self):
        outside = self.root / "outside"
        outside.mkdir()
        target = outside / "header.h"
        target.write_text("version1\n")
        link = self.tree / "linked"
        link.symlink_to(outside, target_is_directory=True)
        self.run_cache()
        self.modify_preserving_time(target)
        self.assertTrue(self.run_cache())
        # Same bytes at a different SDK/tool target still changes its identity.
        alternative = self.root / "alternative"
        alternative.mkdir()
        (alternative / "header.h").write_text(target.read_text())
        link.unlink()
        link.symlink_to(alternative, target_is_directory=True)
        self.assertTrue(self.run_cache())

    def test_tool_contents_and_availability(self):
        self.run_cache()
        times = self.tool.stat()
        self.tool.write_text(self.tool.read_text() + "# new compiler\n")
        os.utime(self.tool, ns=(times.st_atime_ns, times.st_mtime_ns))
        self.assertTrue(self.run_cache())
        extra = self.tools / "new-optional-tool"
        extra.write_text("#!/bin/sh\n")
        extra.chmod(0o755)
        self.assertTrue(self.run_cache())
        extra.unlink()
        self.assertTrue(self.run_cache())

    def test_complete_arguments(self):
        self.run_cache()
        self.command += ["CFLAGS=-O1", "LDFLAGS=-new", "--with-feature"]
        self.assertTrue(self.run_cache())
        self.assertTrue((self.build / "reset").exists())

    def test_corrupt_state_and_output(self):
        self.run_cache()
        for state in ("{", "[]", '{"schema":999}', '{"schema":1,"inputs":null,"outputs":{}}'):
            self.stamp.write_text(state)
            self.assertTrue(self.run_cache())
        self.outputs[0].write_text("changed Makefile")
        self.assertTrue(self.run_cache())
        self.outputs[1].unlink()
        self.assertTrue(self.run_cache())

    def test_make_graph_refresh_preserves_cache_but_rejects_configuration_changes(self):
        self.run_cache()
        self.outputs[0].write_text("new dependency graph from successful make")
        cache.record_makefile(self.stamp, self.outputs[0])
        self.assertFalse(self.run_cache())
        self.outputs[2].write_text("unexpected configure header changed")
        with self.assertRaises(RuntimeError):
            cache.record_makefile(self.stamp, self.outputs[0])
        self.assertFalse(self.stamp.exists())

    def test_failure_does_not_save_state(self):
        self.run_cache()
        self.command = [sys.executable, "-c", "raise SystemExit(7)"]
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_cache()
        self.assertFalse(self.stamp.exists())
        self.command = [sys.executable, "-c", "from pathlib import Path; Path('config.status').unlink()"]
        with self.assertRaises(RuntimeError):
            self.run_cache()
        self.assertFalse(self.stamp.exists())


if __name__ == "__main__":
    unittest.main()
