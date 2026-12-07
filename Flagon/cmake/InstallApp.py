#!/usr/bin/env python3
"""Validate and atomically install Flagon without replacing an active runtime."""

from __future__ import annotations

import argparse
import ctypes
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time


class InstallError(Exception):
    pass


def executable_paths() -> list[tuple[int, Path]]:
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
    libproc.proc_listpids.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_int]
    libproc.proc_listpids.restype = ctypes.c_int
    libproc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    libproc.proc_pidpath.restype = ctypes.c_int
    needed = libproc.proc_listpids(1, 0, None, 0)
    if needed <= 0:
        raise InstallError('Cannot enumerate processes; installation stopped.')
    pids = (ctypes.c_int * (needed // ctypes.sizeof(ctypes.c_int) + 128))()
    count = libproc.proc_listpids(1, 0, pids, ctypes.sizeof(pids))
    if count <= 0:
        raise InstallError('Cannot enumerate processes; installation stopped.')
    result = []
    for pid in pids[:count // ctypes.sizeof(ctypes.c_int)]:
        if pid <= 0:
            continue
        buffer = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(pid, buffer, len(buffer)) > 0:
            result.append((pid, Path(os.fsdecode(buffer.value)).resolve()))
    return result


def runtime_processes(destination: Path, legacy_runtime: Path) -> list[tuple[int, Path]]:
    roots = [(destination / 'Contents/Helpers/Game.app').resolve(), legacy_runtime.resolve()]
    return [(pid, path) for pid, path in executable_paths()
            if any(path == root or root in path.parents for root in roots)]


def require_runtime_idle(destination: Path, legacy_runtime: Path) -> None:
    running = runtime_processes(destination, legacy_runtime)
    if running:
        details = '\n'.join(f'  PID {pid}: {path}' for pid, path in running)
        raise InstallError('A Flagon runtime is still running. Quit its apps before updating.\n' + details)


def gui_processes(destination: Path) -> list[int]:
    executable = (destination / 'Contents/MacOS/Flagon').resolve()
    return [pid for pid, path in executable_paths() if path == executable]


def validate_bundle(bundle: Path) -> dict:
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(bundle)], check=True)
    contents = bundle / 'Contents'
    executable = contents / 'MacOS/Flagon'
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise InstallError('Staged Flagon executable is missing or not executable.')
    runtime = contents / 'Helpers/Game.app/Contents'
    verifier = Path(__file__).resolve().parents[2] / 'cmake/scripts/VerifyRuntimeManifest.py'
    subprocess.run([sys.executable, str(verifier), str(runtime)], check=True)
    with (contents / 'Info.plist').open('rb') as handle:
        return plistlib.load(handle)


def quit_gui(destination: Path) -> None:
    if not gui_processes(destination):
        return
    escaped = str(destination).replace('\\', '\\\\').replace('"', '\\"')
    try:
        subprocess.run(['/usr/bin/osascript', '-e', f'tell application "{escaped}" to quit'],
                       check=True, timeout=15, capture_output=True, text=True)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise InstallError('Flagon did not accept the quit request; the existing app was preserved.') from error
    for _ in range(50):
        if not gui_processes(destination):
            return
        time.sleep(0.1)
    raise InstallError('Flagon is still running; the existing app was preserved.')


def atomic_replace(stage: Path, destination: Path) -> None:
    if not destination.exists():
        os.rename(stage, destination)
        return
    libc = ctypes.CDLL(None, use_errno=True)
    rename = libc.renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    # RENAME_SWAP exchanges directory entries atomically on the same filesystem.
    if rename(os.fsencode(stage), os.fsencode(destination), 0x00000002) != 0:
        error = ctypes.get_errno()
        raise InstallError(f'Atomic replacement failed; the existing app was preserved: {os.strerror(error)}')


def install(source: Path, destination: Path, legacy_runtime: Path) -> None:
    if not source.is_dir() or source.resolve() == destination.resolve() or destination.is_symlink():
        raise InstallError('Invalid source or installation destination.')
    destination.parent.mkdir(parents=True, exist_ok=True)
    lock_path = destination.parent / f'.{destination.stem}.install.lock'
    with lock_path.open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise InstallError('Another Flagon installation is already in progress.') from error
        require_runtime_idle(destination, legacy_runtime)
        stage = Path(tempfile.mkdtemp(prefix=f'.{destination.stem}.install-', suffix='.app', dir=destination.parent))
        try:
            # ditto preserves framework symlinks, executable permissions and signed resources.
            subprocess.run(['/usr/bin/ditto', str(source), str(stage)], check=True)
            info = validate_bundle(stage)
            require_runtime_idle(destination, legacy_runtime)
            quit_gui(destination)
            require_runtime_idle(destination, legacy_runtime)
            if gui_processes(destination):
                raise InstallError('Flagon restarted during installation; the existing app was preserved.')
            atomic_replace(stage, destination)
            print(f"Installed {destination} ({info.get('FlagonBuildSHA', 'unknown')}, "
                  f"{info.get('FlagonBuildDate', 'unknown')})")
        finally:
            # Before a successful swap this is the rejected copy; afterwards it is the old app.
            if stage.exists():
                try:
                    shutil.rmtree(stage)
                except OSError as error:
                    print(f'Could not remove staging directory {stage}: {error}', file=sys.stderr)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', required=True, type=Path)
    parser.add_argument('--destination', type=Path, default=Path('/Applications/Flagon.app'))
    parser.add_argument('--legacy-runtime', type=Path,
                        default=Path.home() / 'Library/Application Support/dev.cyyever.Flagon/Libraries/Wine')
    args = parser.parse_args()
    try:
        install(args.source.resolve(), Path(os.path.abspath(args.destination)), args.legacy_runtime)
    except (InstallError, OSError, subprocess.SubprocessError, plistlib.InvalidFileException, ValueError) as error:
        print(f'Flagon installation stopped: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
