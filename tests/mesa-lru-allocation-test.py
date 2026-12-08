#!/usr/bin/env python3
"""Check ownership on every allocation failure in Mesa's actual LRU helper."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile


def main():
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=root / "vendor/mesa/src/util/disk_cache_os.c")
    args = parser.parse_args()
    source = args.source.read_text()
    start = source.index("struct lru_file {")
    end = source.index("/* Is entry a regular file", start)
    helper = source[start:end]
    if helper.count("\nchoose_lru_file_matching(") != 1 or helper.count("\nfree_lru_file_list(") != 1:
        raise RuntimeError("Mesa LRU helper changed; update the extraction boundaries")
    sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
    compiler = root / "vendor/llvm23/bin/clang"
    with tempfile.TemporaryDirectory(prefix="flagon-mesa-lru-build-") as temporary:
        work = Path(temporary)
        (work / "lru-production.h").write_text(helper)
        executable = work / "lru-test"
        subprocess.run([
            str(compiler), "-arch", "arm64", "-isysroot", sdk, "-std=gnu23", "-O1", "-g",
            # Mesa's list_container_of computes member offsets from a null sample;
            # use ASan plus explicit ownership checks, without UBSan's null model.
            "-DHAVE_DIRENT_D_TYPE", "-fsanitize=address", "-fno-sanitize-recover=all",
            "-I" + str(work), "-I" + str(root / "vendor/mesa/src"),
            str(root / "tests/mesa/lru_allocation.c"), "-o", str(executable),
        ], check=True)
        env = os.environ.copy()
        # ASan reads common flags from all three variables, in this order.
        for options in ("ASAN_OPTIONS", "LSAN_OPTIONS", "UBSAN_OPTIONS"):
            env[options] = env.get(options, "") + ":detect_leaks=1:leak_check_at_exit=1:exitcode=77"
            if options != "LSAN_OPTIONS":
                env[options] += ":halt_on_error=1"
        subprocess.run([str(executable)], env=env, check=True)


if __name__ == "__main__":
    main()
