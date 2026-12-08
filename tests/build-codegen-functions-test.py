#!/usr/bin/env python3
"""Exercise the production native-codegen checks on disposable Mach-O fixtures."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

REPO = Path(__file__).resolve().parents[1]
MODULES = ("ntdll.so", "win32u.so", "winemac.so", "winevulkan.so", "winecoreaudio.so")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clang", type=Path, default=Path("/Library/Developer/CommandLineTools/usr/bin/clang"))
    parser.add_argument("--objdump", type=Path, default=REPO / "vendor/llvm23/bin/llvm-objdump")
    parser.add_argument("--strip", type=Path, default=Path("/Library/Developer/CommandLineTools/usr/bin/strip"))
    args = parser.parse_args()
    source = (REPO / "tests/build-codegen-contract-test.sh").read_text()
    checks = source.split("# 3. Wine Unix .so modules:", 1)[1].split("# 4. If vendor/", 1)[0]
    checks = "set -euo pipefail\nfail=0\n# 3. Wine Unix .so modules:" + checks + "\nexit \"$fail\"\n"
    with tempfile.TemporaryDirectory(prefix="flagon codegen ") as temporary:
        work = Path(temporary)
        sdk = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
        modes = (("optimized", 40, ["-O2", "-fno-omit-frame-pointer"]),
                 ("unoptimized", 40, ["-O0", "-fno-omit-frame-pointer"]),
                 ("no_frame_pointer", 40, ["-O2", "-fomit-frame-pointer"]),
                 ("missing_starts", 40, ["-O2", "-fno-omit-frame-pointer", "-Wl,-no_function_starts"]),
                 ("small_starts", 3, ["-O2", "-fno-omit-frame-pointer"]))
        outputs = {}
        for name, count, flags in modes:
            path = work / name
            path.mkdir()
            c = path / "fixture.c"
            c.write_text("\n".join(
                f"__attribute__((noinline, visibility(\"hidden\"))) int function_{i}(int x) {{ return (x + {i}) * 3; }}"
                for i in range(count)) +
                "\n__attribute__((visibility(\"default\"))) int exported(int x) { return function_0(x); }\n")
            binary = path / "fixture.dylib"
            subprocess.run([str(args.clang), "-target", "x86_64-apple-macos27.0", "-isysroot", sdk,
                            "-dynamiclib", *flags, str(c), "-o", str(binary)], check=True)
            # Run the actual five-module shell checks; no fixture executable runs.
            for module in MODULES:
                (path / module).symlink_to(binary.name)
            env = dict(os.environ, OBJDUMP=str(args.objdump), FLAGON_WINE_NATIVE=str(path))
            original = subprocess.run(["/bin/bash", "-c", checks], env=env, capture_output=True, text=True)
            subprocess.run([str(args.strip), "-S", "-x", str(binary)], check=True)
            stripped = subprocess.run(["/bin/bash", "-c", checks], env=env, capture_output=True, text=True)
            for label, process in (("original", original), ("stripped", stripped)):
                expected_pass = name == "optimized"
                if (process.returncode == 0) != expected_pass:
                    raise AssertionError(f"{name} {label}: exit {process.returncode}\n{process.stdout}\n{process.stderr}")
            original_counts = re.findall(r"funcs=(\d+)", original.stdout)
            stripped_counts = re.findall(r"funcs=(\d+)", stripped.stdout)
            if original_counts != stripped_counts or len(original_counts) != 5:
                raise AssertionError(f"Function counts changed after strip: {name}: {original_counts} != {stripped_counts}")
            reason = {"unoptimized": "looks unoptimized", "no_frame_pointer": "lost frame pointers",
                      "missing_starts": "missing or unexpectedly small LC_FUNCTION_STARTS",
                      "small_starts": "missing or unexpectedly small LC_FUNCTION_STARTS"}.get(name)
            if reason and (reason not in original.stdout or reason not in stripped.stdout):
                raise AssertionError(f"Missing explicit failure reason: {name}\n{stripped.stdout}")
            outputs[name] = original_counts[0]
            print(f"PASS: {name} explicit result and identical {original_counts[0]} function starts before/after strip")
        print(f"PASS: {len(outputs)} real Mach-O modes, original + stripped, each through all five production module checks")


if __name__ == "__main__":
    main()
