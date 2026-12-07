#!/usr/bin/env python3
"""Run the shipped app's 32/64-bit runtime after moving it, with isolated state.

Usage: python3 tests/bundle-relocation-test.py [/path/to/Flagon.app]
Only probe compilation uses the checkout. Runtime launches inherit no loader,
ICD, Wine or library-path overrides. An isolated HOME contains a deliberately
stale global ICD registration; the runtime must use only its bundled driver.
"""

import json
import os
from pathlib import Path
import pwd
import shutil
import subprocess
import sys
import tempfile
import time


PROJECT = Path(__file__).resolve().parents[1]


sys.dont_write_bytecode = True
sys.path.insert(0, str(PROJECT / "cmake/scripts"))
from VerifyRuntimeManifest import verify_manifest
sys.path.insert(0, str(PROJECT / "Flagon/cmake"))
from InstallApp import runtime_processes


def main():
    original = Path(sys.argv[1] if len(sys.argv) > 1 else os.environ.get("FLAGON_APP_PATH", "/Applications/Flagon.app")).resolve()
    assert original.is_dir(), f"App not found: {original}"
    work = Path(tempfile.mkdtemp(prefix="flagon relocation ")).resolve()
    print(f"Artifacts: {work}", flush=True)
    relocated = work / "Moved Applications/Flagon.app"
    subprocess.run(["/usr/bin/ditto", str(original), str(relocated)], check=True)
    contents = relocated / "Contents/Helpers/Game.app/Contents"
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(relocated)], check=True)
    runtime_id = verify_manifest(contents)
    print(f"Manifest/signature PASS: {runtime_id}", flush=True)
    wine, server = contents / "MacOS/wine", contents / "Helpers/wineserver"
    home, prefix, temporary = work / "Isolated Home", work / "Fresh Prefix", work / "Temporary Files"
    for path in (home, temporary):
        path.mkdir()
    user = pwd.getpwuid(os.getuid()).pw_name
    environment = {"PATH": "/usr/bin:/bin", "HOME": str(home), "USER": user, "LOGNAME": user,
                   "TMPDIR": str(temporary), "XDG_CONFIG_HOME": str(home / ".config"),
                   "XDG_DATA_HOME": str(home / ".local/share"), "LANG": "en_US.UTF-8",
                   "WINEPREFIX": str(prefix), "WINEDEBUG": "-all"}
    # Reproduce an upgrade from the former per-user Libraries/ICD installation.
    # Keep the decoy valid and signed so an unintended global search can load it.
    external_driver = work / "Legacy Libraries/KosmicKrisp/libvulkan_kosmickrisp.dylib"
    external_driver.parent.mkdir(parents=True)
    shutil.copy2(contents / "Frameworks/libvulkan_kosmickrisp.dylib", external_driver)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(external_driver)], check=True)
    registration = home / ".local/share/vulkan/icd.d/kosmickrisp_icd.x86_64.json"
    registration.parent.mkdir(parents=True)
    icd = json.loads((contents / "Resources/vulkan/icd.d/kosmickrisp.json").read_text())
    icd["ICD"]["library_path"] = str(external_driver)
    registration.write_text(json.dumps(icd) + "\n")
    successful = False
    try:
        # Compile outside the copied app, which stays sealed throughout the test.
        for arch in ("i686", "x86_64"):
            subprocess.run([str(PROJECT / f"vendor/llvm23/bin/{arch}-w64-mingw32-clang"),
                            "-O2", "-Wall", "-Wextra", "-Werror", "-I", str(PROJECT / "vendor/x86-deps/include"),
                            str(PROJECT / "tests/bundle-runtime-probe.c"), "-o", str(work / f"probe-{arch}.exe")], check=True)
        with (work / "wineboot.log").open("w") as log:
            subprocess.run([str(wine), "wineboot", "--init"], cwd=work, env={**environment, "WINEDLLOVERRIDES": "mscoree,mshtml="},
                           stdout=log, stderr=subprocess.STDOUT, timeout=180, check=True)
        old_locations = [str(original)]
        for round_index in range(2):
            if round_index:
                # Preserve the initialized prefix while moving the app again.
                # -k returns 1 when the last client already let the server exit.
                subprocess.run([str(server), "-k"], env=environment, capture_output=True, timeout=20)
                subprocess.run([str(server), "-w"], env=environment, capture_output=True, timeout=20, check=True)
                assert not runtime_processes(relocated, work / "No Legacy Runtime"), "Runtime did not stop before moving"
                old_locations.append(str(relocated))
                destination = work / "Moved Again With Spaces/Flagon.app"
                destination.parent.mkdir()
                relocated.rename(destination)
                relocated = destination
                contents = relocated / "Contents/Helpers/Game.app/Contents"
                wine, server = contents / "MacOS/wine", contents / "Helpers/wineserver"
                print("Reusing the same prefix after moving the app again", flush=True)
            for arch, bits in (("i686", 32), ("x86_64", 64)):
                log_path = work / f"probe-{round_index}-{bits}.log"
                pe_arch = "i386" if bits == 32 else "x86_64"
                protected_dll = "Z:" + str(contents / f"Resources/Wine/{pe_arch}-windows/kernel32.dll").replace("/", "\\")
                mapped = set()
                observed_processes = set()
                with log_path.open("w") as log:
                    process = subprocess.Popen([str(wine), str(work / f"probe-{arch}.exe"), protected_dll], cwd=work,
                                               env={**environment, "VK_LOADER_DEBUG": "driver", "DYLD_PRINT_LIBRARIES": "1"},
                                               stdout=log, stderr=subprocess.STDOUT)
                    try:
                        deadline = time.monotonic() + 60
                        while process.poll() is None and time.monotonic() < deadline:
                            observed_processes.update(runtime_processes(relocated, work / "No Legacy Runtime"))
                            snapshot = subprocess.run(["/usr/sbin/lsof", "-Fn", "-p", str(process.pid)],
                                                      capture_output=True, text=True, timeout=10)
                            mapped.update(line[1:] for line in snapshot.stdout.splitlines() if line.startswith("n"))
                            time.sleep(0.1)
                        assert process.wait(timeout=1) == 0, f"{bits}-bit probe failed: {log_path}"
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                output = log_path.read_text(errors="replace")
                assert f"PASS {bits}-bit parent" in output and f"PASS {bits}-bit child" in output, output
                assert f"PASS bundle DLL protection {bits}-bit" in output, output
                assert f"DEVICE {bits}-bit " in output, output
                assert (process.pid, wine.resolve()) in observed_processes, "Installer missed the running Rosetta Wine parent"
                assert any(path == server.resolve() for _, path in observed_processes), "Installer missed native wineserver"
                server_pid = next(pid for pid, path in observed_processes if path == server.resolve())
                print(f"Detected Wine PID {process.pid}: {wine}\nDetected wineserver PID {server_pid}: {server}", flush=True)
                (work / f"processes-{round_index}-{bits}.log").write_text(
                    "\n".join(f"{pid} {path}" for pid, path in sorted(observed_processes)) + "\n")
                evidence = "\n".join(sorted(mapped)) + "\n" + output
                # The loader also prints unused compile-time search candidates.
                # Only mapped files and discovered manifests prove a dependency.
                loaded = "\n".join(sorted(mapped)) + "\n" + "\n".join(
                    line for line in output.splitlines() if "Found ICD manifest file" in line)
                (work / f"mapped-{round_index}-{bits}.log").write_text("\n".join(sorted(mapped)) + "\n")
                for native in ("ntdll.so", "libvulkan_kosmickrisp.dylib"):
                    assert str(contents / "Frameworks" / native) in evidence, f"No relocated module evidence for {native}: {log_path}"
                for forbidden in (str(PROJECT / "vendor"), "/Libraries/Wine/", "/Libraries/KosmicKrisp/",
                                  str(external_driver), str(registration), *old_locations):
                    assert forbidden not in loaded, f"External runtime dependency: {forbidden}"
                print(f"PASS move {round_index + 1}: {bits}-bit parent/child, Vulkan, stale ICD isolation, module paths, installer busy detection", flush=True)
            assert verify_manifest(contents) == runtime_id
            subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(relocated)], check=True)
        successful = True
    finally:
        subprocess.run([str(server), "-k"], env=environment, capture_output=True, timeout=20)
        subprocess.run([str(server), "-w"], env=environment, capture_output=True, timeout=20, check=True)
        if successful:
            shutil.rmtree(work)
        else:
            print(f"Failure artifacts retained: {work}", file=sys.stderr)
    print("PASS relocated app: fresh and existing prefix, stale global ICD ignored, 32/64-bit children, Vulkan, DLL protection, manifest and signatures")


if __name__ == "__main__":
    main()
