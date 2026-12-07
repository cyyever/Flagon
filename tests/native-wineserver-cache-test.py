#!/usr/bin/env python3
"""Exercise the real native-server Ninja cache in an isolated tiny source tree."""
from pathlib import Path
import json
import os
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]


class NativeServerCacheTest(unittest.TestCase):
    def test_incremental_dependencies(self):
        with tempfile.TemporaryDirectory(prefix="flagon server cache ") as temporary:
            root = Path(temporary)
            source, stage, wrappers = root / "wine", root / "stage", root / "wrappers"
            for path in (source / "server", source / "include", source / "build/include", stage / "bin", wrappers):
                path.mkdir(parents=True, exist_ok=True)
            wrapper = wrappers / "clang23-macos-arm64"
            wrapper.write_bytes((REPO / "build/clang23-macos-bin/clang23-macos-arm64").read_bytes())
            wrapper.chmod(0o755)
            (source / "server/main.c").write_text('#include "config.h"\nint value(void);\nint main(void) { return value() != EXPECTED; }\n')
            implementation = source / "server/value.c"
            implementation.write_text('#include "value.h"\nint value(void) { return VALUE; }\n')
            header = source / "server/value.h"
            header.write_text('#define VALUE 7\n')
            config = source / "build/include/config.h"
            config.write_text('#define EXPECTED 7\n')
            script = root / "build.cmake"
            script.write_text(f'''include("{REPO}/cmake/scripts/Common.cmake")
set(_wine_src "{source}")
set(_wine_stage "{stage}")
set(CLANG23_BIN "{wrappers}")
set(USE_CCACHE FALSE)
set(BUILD_JOBS 2)
if(DEFINED TEST_CFLAGS)
    set(WINE_UNIX_OPT_FLAGS "${{TEST_CFLAGS}}")
endif()
include("{REPO}/cmake/scripts/BuildWineServer.cmake")
''')
            objects = source / "build/server-arm64"
            binary = stage / "bin/wineserver"

            def build(*arguments, success=True):
                result = subprocess.run(["cmake", *arguments, "-P", str(script)], text=True,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                self.assertEqual(result.returncode == 0, success, result.stdout)
                return result.stdout

            def snapshot():
                return {name: (objects / name).stat().st_mtime_ns for name in
                        ("main.o", "value.o", "wineserver", "build.ninja", "compile_commands.json", "toolchain.stamp")}

            build()
            self.assertEqual(subprocess.run([str(binary)]).returncode, 0)
            initial, staged_time = snapshot(), binary.stat().st_mtime_ns
            self.assertIn("no work to do", build())
            self.assertEqual(snapshot(), initial)
            self.assertEqual(binary.stat().st_mtime_ns, staged_time)
            database = json.loads((objects / "compile_commands.json").read_text())
            self.assertEqual(len(database), 2)

            # A local header rebuilds its dependent TU, and actually changes the result.
            header.write_text('#define VALUE 8\n')
            build()
            changed = snapshot()
            self.assertEqual(changed["main.o"], initial["main.o"])
            self.assertNotEqual(changed["value.o"], initial["value.o"])
            self.assertEqual(subprocess.run([str(binary)]).returncode, 1)

            # Generated configure headers must also remain dependencies.
            config.write_text('#define EXPECTED 8\n')
            build()
            generated = snapshot()
            self.assertNotEqual(generated["main.o"], changed["main.o"])
            self.assertEqual(generated["value.o"], changed["value.o"])
            self.assertEqual(subprocess.run([str(binary)]).returncode, 0)

            # Replacing a tool with preserved mtime must invalidate the cache.
            tool_time = wrapper.stat()
            wrapper.write_text(wrapper.read_text() + "# changed tool payload\n")
            os.utime(wrapper, ns=(tool_time.st_atime_ns, tool_time.st_mtime_ns))
            build()
            tool_changed = snapshot()
            self.assertNotEqual(tool_changed["toolchain.stamp"], generated["toolchain.stamp"])
            self.assertNotEqual(tool_changed["main.o"], generated["main.o"])
            self.assertNotEqual(tool_changed["value.o"], generated["value.o"])

            build("-DTEST_CFLAGS=-O1 -DNDEBUG")
            flags_changed = snapshot()
            self.assertNotEqual(flags_changed["main.o"], tool_changed["main.o"])
            self.assertNotEqual(flags_changed["value.o"], tool_changed["value.o"])

            # The full SDK/configure contract also invalidates the separate server cache.
            contract = source / "build/.flagon-configure.json"
            contract.write_text(json.dumps({"build_inputs": "sdk-contract-one"}))
            build()
            sdk_before = snapshot()
            contract_time = contract.stat()
            contract.write_text(json.dumps({"build_inputs": "sdk-contract-two"}))
            os.utime(contract, ns=(contract_time.st_atime_ns, contract_time.st_mtime_ns))
            build()
            sdk_after = snapshot()
            self.assertNotEqual(sdk_after["main.o"], sdk_before["main.o"])
            self.assertNotEqual(sdk_after["value.o"], sdk_before["value.o"])

            # New/removed source files update the link inputs and compile database.
            extra = source / "server/extra.c"
            extra.write_text('int extra(void) { return 1; }\n')
            build()
            self.assertEqual(len(json.loads((objects / "compile_commands.json").read_text())), 3)
            extra.unlink()
            build()
            self.assertEqual(len(json.loads((objects / "compile_commands.json").read_text())), 2)

            # A missing dependency fails rather than staging a previously built executable.
            staged_time = binary.stat().st_mtime_ns
            header.unlink()
            build(success=False)
            self.assertEqual(binary.stat().st_mtime_ns, staged_time)


if __name__ == "__main__":
    unittest.main()
