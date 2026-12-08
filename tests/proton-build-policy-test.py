#!/usr/bin/env python3
"""Capture the real Wine configure boundary in a disposable tree; never build Wine."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]


class ProtonBuildPolicyTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="flagon wine policy ")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        (self.root / "cmake").mkdir()
        shutil.copyfile(REPO / "cmake/BuildPolicy.cmake", self.root / "cmake/BuildPolicy.cmake")
        shutil.copyfile(REPO / "cmake/scripts/BuildProton.cmake", self.scripts / "BuildProton.cmake")
        self.source = self.root / "vendor/proton-wine"
        for name in ("configure.ac", "VERSION", "server/protocol.def", "tools/make_requests",
                     "tools/make_specfiles", "dlls/winevulkan/make_vulkan", "dlls/winevulkan/vk.xml"):
            path = self.source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture\n")
        (self.root / "deps").mkdir()
        (self.root / "deps/.built").touch()
        self.build = self.source / "build"
        self.common = self.scripts / "Common.cmake"
        self.common.write_text(r'''
cmake_minimum_required(VERSION 3.30)
set(REPO_ROOT "${FIXTURE_ROOT}")
set(VENDOR_DIR "${FIXTURE_ROOT}/vendor")
set(BUILD_ROOT_DIR "${FIXTURE_ROOT}/build")
set(FLAGON_CMAKE_BINARY_DIR "${FIXTURE_ROOT}/cmake-build")
set(X86_DEPS "${FIXTURE_ROOT}/deps")
set(BREW_PREFIX "${FIXTURE_ROOT}/brew")
set(PYTHON3_EXECUTABLE python3)
set(PERL_EXECUTABLE perl)
set(CLANG23_BIN "${FIXTURE_ROOT}/wrappers")
set(USE_CCACHE FALSE)
set(WINE_UNIX_OPT_FLAGS "-O2 -DNDEBUG")
set(WINE_PE_OPT_FLAGS "-O2 -DNDEBUG")
if(BUILD_TYPE STREQUAL "Debug")
    set(WINE_UNIX_OPT_FLAGS "-g -O0")
    set(WINE_PE_OPT_FLAGS "-g -O0")
endif()
set(X86_64_ARCH_FLAGS "-march=x86-64-v3")
set(I386_ARCH_FLAGS "-march=haswell -mfpmath=sse")
include("${FIXTURE_ROOT}/cmake/BuildPolicy.cmake")
if(DEFINED TEST_PE_LINK_OPTIONS)
    set(FLAGON_PE_LINK_OPTIONS "${TEST_PE_LINK_OPTIONS}")
endif()
if(DEFINED TEST_NATIVE_LINK_OPTIONS)
    set(FLAGON_NATIVE_LINK_OPTIONS "${TEST_NATIVE_LINK_OPTIONS}")
endif()
function(flagon_require_clang23_wrappers)
endfunction()
function(flagon_require_llvm_mingw)
endfunction()
function(flagon_require_tools)
endfunction()
function(flagon_write_if_changed path content)
    get_filename_component(directory "${path}" DIRECTORY)
    file(MAKE_DIRECTORY "${directory}")
    file(WRITE "${path}" "${content}")
endfunction()
function(flagon_wine_clean_path output)
    set(${output} "/usr/bin:/bin" PARENT_SCOPE)
endfunction()
function(flagon_run)
    cmake_parse_arguments(PARSE_ARGV 0 ARG "" "WORKING_DIRECTORY" "COMMAND")
    foreach(arg IN LISTS ARG_COMMAND)
        if(arg MATCHES "ProtonConfigureCache.py$")
            file(WRITE "${FIXTURE_ROOT}/configure-args.txt" "")
            foreach(value IN LISTS ARG_COMMAND)
                file(APPEND "${FIXTURE_ROOT}/configure-args.txt" "${value}\n")
            endforeach()
            file(WRITE "${FIXTURE_ROOT}/flags-signature.txt" "${_flags_sig}")
            message(FATAL_ERROR "CONFIGURE_CAPTURE_COMPLETE")
        endif()
    endforeach()
endfunction()
''')

    def capture(self, build_type="Release", pe_link=None, native_link=None):
        command = ["cmake", f"-DFIXTURE_ROOT={self.root}", f"-DBUILD_TYPE={build_type}"]
        if pe_link is not None:
            command.append(f"-DTEST_PE_LINK_OPTIONS={pe_link}")
        if native_link is not None:
            command.append(f"-DTEST_NATIVE_LINK_OPTIONS={native_link}")
        command += ["-P", str(self.scripts / "BuildProton.cmake")]
        process = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(process.returncode, 0)
        self.assertIn("CONFIGURE_CAPTURE_COMPLETE", process.stdout + process.stderr)
        args = (self.root / "configure-args.txt").read_text().splitlines()
        flags = {arg.split("=", 1)[0]: arg.split("=", 1)[1] for arg in args if "=" in arg}
        return args, flags, (self.root / "flags-signature.txt").read_text()

    def test_build_types_forward_full_policy(self):
        for build_type in ("Debug", "Release", "RelWithDebInfo", "MinSizeRel"):
            with self.subTest(build_type=build_type):
                args, flags, _ = self.capture(build_type)
                for key in ("CFLAGS", "OBJCFLAGS", "CXXFLAGS", "i386_CFLAGS", "x86_64_CFLAGS",
                            "i386_CXXFLAGS", "x86_64_CXXFLAGS"):
                    self.assertIn("-fvisibility=hidden", flags[key])
                    self.assertNotIn(";", flags[key])
                for arch in ("i386", "x86_64"):
                    self.assertIn("-ffunction-sections", flags[arch + "_CFLAGS"])
                    self.assertIn("-fdata-sections", flags[arch + "_CFLAGS"])
                    self.assertIn(flags[arch + "_CFLAGS"], flags[arch + "_CXXFLAGS"])
                    self.assertIn("-fvisibility-inlines-hidden", flags[arch + "_CXXFLAGS"])
                    expected = "" if build_type == "Debug" else "-Wl,--gc-sections"
                    self.assertEqual(flags[arch + "_LDFLAGS"], expected)
                self.assertIn("-fvisibility-inlines-hidden", flags["CXXFLAGS"])
                self.assertEqual(flags["CFLAGS"], flags["OBJCFLAGS"])
                self.assertEqual("-Wl,-dead_strip" in flags["LDFLAGS"], build_type != "Debug")
                self.assertEqual("-Wl,-dead_strip_dylibs" in flags["LDFLAGS"], build_type != "Debug")
                policy = str(self.root / "cmake/BuildPolicy.cmake")
                self.assertIn(policy, args)
                self.assertEqual(args[args.index(policy) - 1], "--tree")
                self.assertNotIn("-flto", " ".join(args))
                self.assertNotIn("--icf", " ".join(args))

    def test_link_only_policy_change_invalidates_old_tree(self):
        _, _, original = self.capture()
        self.build.mkdir(exist_ok=True)
        (self.build / "Makefile").write_text("old makefile")
        (self.build / ".flagon-cflags").write_text(original + "\n")
        sentinel = self.build / "old.o"
        sentinel.write_text("existing compiled object")
        _, _, repeated = self.capture()
        self.assertEqual(repeated, original)
        self.assertTrue(sentinel.exists(), "identical policy must preserve incremental objects")
        _, _, changed = self.capture(pe_link="-Wl,--no-gc-sections")
        self.assertNotEqual(changed, original)
        self.assertFalse(sentinel.exists(), "PE link-only change must invalidate stale outputs")
        (self.build / "Makefile").write_text("old makefile")
        (self.build / ".flagon-cflags").write_text(changed + "\n")
        sentinel.write_text("existing compiled object")
        _, _, native_changed = self.capture(pe_link="-Wl,--no-gc-sections", native_link="")
        self.assertNotEqual(native_changed, changed)
        self.assertFalse(sentinel.exists(), "native link-only change must invalidate stale outputs")

    def test_missing_policy_is_rejected(self):
        self.common.write_text(self.common.read_text() + "\nunset(FLAGON_PE_COMPILE_OPTIONS)\n")
        process = subprocess.run(["cmake", f"-DFIXTURE_ROOT={self.root}", "-DBUILD_TYPE=Release", "-P",
                                  str(self.scripts / "BuildProton.cmake")], capture_output=True, text=True)
        self.assertNotEqual(process.returncode, 0)
        self.assertIn("Build policy FLAGON_PE_COMPILE_OPTIONS is missing", process.stdout + process.stderr)
        self.assertFalse((self.root / "configure-args.txt").exists())


if __name__ == "__main__":
    unittest.main()
