#!/usr/bin/env python3
"""Compile/link the native policy and exercise its public ABI and initializer."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
CLT = Path("/Library/Developer/CommandLineTools")


def run(*args, **kwargs):
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, **kwargs)
    if result.returncode:
        raise AssertionError(f"Command failed ({result.returncode}): {args}\n{result.stdout}")
    return result.stdout


class BuildPolicyTest(unittest.TestCase):
    def test_native_abi_and_profiles(self):
        with tempfile.TemporaryDirectory(prefix="flagon build policy ") as temporary:
            source = Path(temporary)
            (source / "library.c").write_text('''
static int initialized;
__attribute__((constructor)) static void initialize(void) { initialized = 42; }
int unused_internal(void) { return 73; }
__attribute__((visibility("default"))) int public_api(void) { return initialized; }
''')
            (source / "probe.c").write_text('''
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv) {
    if (argc != 2) return 1;
    void *module = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!module) { fprintf(stderr, "%s\\n", dlerror()); return 2; }
    int (*api)(void) = (int (*)(void))dlsym(module, "public_api");
    int failed = !api || api() != 42 || dlsym(module, "unused_internal");
    dlclose(module);
    return failed;
}
''')
            (source / "CMakeLists.txt").write_text(f'''
cmake_minimum_required(VERSION 3.30)
project(PolicyProbe LANGUAGES C)
include("{REPO}/cmake/BuildPolicy.cmake")
add_library(policy SHARED library.c)
flagon_target_build_policy(policy)
add_executable(probe probe.c)
flagon_target_build_policy(probe)
file(WRITE "${{CMAKE_BINARY_DIR}}/strip.txt" "${{FLAGON_STRIP_BINARIES}}")
''')
            environment = dict(os.environ, DEVELOPER_DIR=str(CLT))
            for profile in ("Release", "MinSizeRel", "RelWithDebInfo", "Debug"):
                with self.subTest(profile=profile):
                    build = source / profile
                    run("cmake", "-S", str(source), "-B", str(build), "-G", "Ninja",
                        f"-DCMAKE_BUILD_TYPE={profile}",
                        f"-DCMAKE_C_COMPILER={REPO}/vendor/llvm23/bin/clang",
                        f"-DCMAKE_OSX_SYSROOT={CLT}/SDKs/MacOSX.sdk", env=environment)
                    run("cmake", "--build", str(build), env=environment)
                    library = build / "libpolicy.dylib"
                    run(str(build / "probe"), str(library), env=environment)
                    symbols = run("/usr/bin/nm", "-a", str(library))
                    self.assertIn("_public_api", symbols)
                    self.assertEqual("_unused_internal" in symbols, profile == "Debug")
                    self.assertEqual((build / "strip.txt").read_text(),
                                     "TRUE" if profile in ("Release", "MinSizeRel") else "FALSE")
                    if profile in ("Debug", "RelWithDebInfo"):
                        obj = build / "CMakeFiles/policy.dir/library.c.o"
                        self.assertIn("__debug_info", run("/usr/bin/otool", "-l", str(obj)))


if __name__ == "__main__":
    unittest.main()
