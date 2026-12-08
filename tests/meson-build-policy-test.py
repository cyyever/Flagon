#!/usr/bin/env python3
"""Exercise CMake policy forwarding and profile changes in a real Meson cross build."""
import ast
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
LLVM = REPO / "vendor/llvm23/bin"
CLT = Path("/Library/Developer/CommandLineTools")


def run(*args, **kwargs):
    result = subprocess.run(args, text=True, capture_output=True, **kwargs)
    if result.returncode:
        raise AssertionError(f"{args}\n{result.stdout}\n{result.stderr}")
    return result.stdout


class MesonBuildPolicyTest(unittest.TestCase):
    def test_cross_build_profiles_and_exports(self):
        with tempfile.TemporaryDirectory(prefix="flagon meson policy ") as temporary:
            source = Path(temporary)
            build = source / "build"
            environment = dict(os.environ, DEVELOPER_DIR=str(CLT), CCACHE_DISABLE="1",
                               TMPDIR=str(source))
            (source / "meson.build").write_text('''
project('policy-probe', ['c', 'cpp'])
shared_library('peprobe', 'pe.cpp', vs_module_defs: 'exports.def', name_prefix: '')
shared_library('nativeprobe', 'native.c', native: true)
''')
            (source / "pe.cpp").write_text('''
extern "C" __declspec(dllexport) int ByDeclaration() { return 11; }
extern "C" int ByDefinition() { return 22; }
extern "C" int unused_internal() { return 33; }
''')
            (source / "exports.def").write_text("EXPORTS\nByDefinition @7\n")
            (source / "native.c").write_text('''
static int entry(void) { return 42; }
__attribute__((visibility("default"))) int (*public_table[])(void) = {entry};
int unused_internal(void) { return 33; }
''')
            cross = source / "cross.ini"
            cross.write_text(f'''
[binaries]
c = '{LLVM}/x86_64-w64-mingw32-clang'
cpp = '{LLVM}/x86_64-w64-mingw32-clang++'
[host_machine]
system = 'windows'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
''')
            native = source / "native.ini"
            native.write_text(f'''
[binaries]
c = ['{LLVM}/clang', '-isysroot', '{CLT}/SDKs/MacOSX.sdk']
cpp = ['{LLVM}/clang++', '-isysroot', '{CLT}/SDKs/MacOSX.sdk']
''')
            emitter = source / "options.cmake"
            emitter.write_text(f'''
include("{REPO}/cmake/BuildPolicy.cmake")
include("{REPO}/cmake/scripts/MesonPolicy.cmake")
flagon_meson_array(pe_c ${{FLAGON_PE_COMPILE_OPTIONS}})
flagon_meson_array(pe_cpp ${{FLAGON_PE_COMPILE_OPTIONS}} ${{FLAGON_PE_CXX_COMPILE_OPTIONS}})
flagon_meson_array(pe_link ${{FLAGON_PE_LINK_OPTIONS}})
flagon_meson_array(native_c ${{FLAGON_NATIVE_COMPILE_OPTIONS}})
flagon_meson_array(native_cpp ${{FLAGON_NATIVE_COMPILE_OPTIONS}} ${{FLAGON_NATIVE_CXX_COMPILE_OPTIONS}})
flagon_meson_array(native_link ${{FLAGON_NATIVE_LINK_OPTIONS}})
flagon_meson_array(escaped "path with spaces" "quote'and\\\\slash")
file(WRITE "{source}/arrays.txt" "${{pe_c}}\\n${{pe_cpp}}\\n${{pe_link}}\\n${{native_c}}\\n${{native_cpp}}\\n${{native_link}}\\n${{escaped}}\\n")
''')
            for profile in ("Release", "Debug"):
                with self.subTest(profile=profile):
                    run("cmake", f"-DBUILD_TYPE={profile}", "-P", str(emitter), env=environment)
                    arrays = (source / "arrays.txt").read_text().splitlines()
                    self.assertEqual(ast.literal_eval(arrays[6]), ["path with spaces", "quote'and\\slash"])
                    forwarded = dict(zip(("c_args", "cpp_args", "c_link_args", "build.c_args",
                                          "build.cpp_args", "build.c_link_args"), arrays[:6]))
                    forwarded["cpp_link_args"] = arrays[2]
                    forwarded["build.cpp_link_args"] = arrays[5]
                    command = ["meson", "setup", str(build), str(source), "--cross-file", str(cross),
                               "--native-file", str(native), f"--buildtype={profile.lower()}",
                               "-Dstrip=false", *[f"-D{k}={v}" for k, v in forwarded.items()]]
                    if build.exists():
                        command.append("--reconfigure")
                    run(*command, env=environment)
                    options = {o["name"]: o["value"] for o in json.loads(
                        run("meson", "introspect", "--buildoptions", str(build), env=environment))}
                    for key, value in forwarded.items():
                        self.assertEqual(options[key], ast.literal_eval(value))
                    self.assertEqual(options["c_link_args"], [] if profile == "Debug" else ["-Wl,--gc-sections"])
                    self.assertFalse(options["b_lto"])
                    self.assertFalse(options["strip"])
                    run("ninja", "-C", str(build), env=environment)
                    exports = run(str(LLVM / "llvm-readobj"), "--coff-exports", str(build / "peprobe.dll"))
                    self.assertIn("Name: ByDeclaration", exports)
                    self.assertIn("Ordinal: 7\n  Name: ByDefinition", exports)
                    self.assertNotIn("Name: unused_internal", exports)
                    native_symbols = run("/usr/bin/nm", "-gUj", str(build / "libnativeprobe.dylib"))
                    self.assertEqual(native_symbols.strip(), "_public_table")
                    before = (build / "build.ninja").read_bytes()
                    if "--reconfigure" not in command:
                        command.append("--reconfigure")
                    run(*command, env=environment)
                    self.assertEqual((build / "build.ninja").read_bytes(), before)
                    self.assertIn("no work to do", run("ninja", "-C", str(build), "-n", env=environment))


if __name__ == "__main__":
    unittest.main()
