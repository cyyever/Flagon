#!/usr/bin/env python3
"""Supervise test-only foreground servers and retain their real exit status.

Wine waits for its server launcher to return after the socket is ready. Keep
that handshake without forking inside ASan/TSan: an unsanitized supervisor waits
for the foreground server, while the launcher returns once that PID owns the
Wine lock. Production binaries and user prefixes are not changed.
"""
import ctypes
import fcntl
import json
import os
import signal
from pathlib import Path
import subprocess
import sys
import time
import uuid


class Flock(ctypes.Structure):
    # Darwin struct flock; this harness runs only on macOS.
    _fields_ = [("start", ctypes.c_longlong), ("length", ctypes.c_longlong),
                ("pid", ctypes.c_int), ("type", ctypes.c_short), ("whence", ctypes.c_short)]


def lock_owner(prefix):
    st = Path(prefix).stat()
    directory = Path(f"/tmp/.wine-{os.getuid()}/server-{st.st_dev:x}-{st.st_ino:x}")
    try:
        with (directory / "lock").open("rb") as lock:
            query = Flock(0, 1, 0, fcntl.F_WRLCK, os.SEEK_SET)
            reply = Flock.from_buffer_copy(fcntl.fcntl(lock, fcntl.F_GETLK, bytes(query)))
            return reply.pid if reply.type != fcntl.F_UNLCK and (directory / "socket").is_socket() else None
    except FileNotFoundError:
        return None


def write_json(path, value):
    temporary = path.with_suffix(f".{os.getpid()}.tmp")
    temporary.write_text(json.dumps(value))
    temporary.replace(path)


def supervise(binary, state, token, arguments):
    prefix = os.environ["WINEPREFIX"]
    ready = state / f"ready-{token}.json"
    with (state / f"server-{token}.stderr.log").open("w") as log:
        process = subprocess.Popen([binary, "-f", *arguments], stdin=subprocess.DEVNULL,
                                   stdout=log, stderr=subprocess.STDOUT)
        record = state / f"server-{process.pid}.json"
        receipt = {"pid": process.pid, "prefix": prefix, "ready": False, "exitcode": None}

        def interrupted(signum, frame):
            raise RuntimeError("sanitizer server supervisor interrupted")

        try:
            signal.signal(signal.SIGTERM, interrupted)
            write_json(record, receipt)
            for _ in range(300):
                result = process.poll()
                if result is not None:
                    # Exit 2 means another server owns the lock, not coverage.
                    write_json(ready, {"result": result if result else 1})
                    return
                if lock_owner(prefix) == process.pid:
                    receipt["ready"] = True
                    write_json(record, receipt)
                    write_json(ready, {"result": 0})
                    process.wait()
                    return
                time.sleep(0.05)
            raise RuntimeError("foreground wineserver readiness timed out")
        finally:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()  # Only the child this supervisor created.
                    process.wait(timeout=5)
            receipt["exitcode"] = process.returncode
            write_json(record, receipt)
            if not ready.exists() and not receipt["ready"]:
                write_json(ready, {"result": 1})


def audit(state, lsan=True):
    records = list(state.glob("server-[0-9]*.json"))
    if not records:
        raise RuntimeError("no instrumented wineserver acquired a prefix lock")
    checked = 0
    for path in records:
        for _ in range(100):
            record = json.loads(path.read_text())
            if record["exitcode"] is not None:
                break
            time.sleep(0.05)
        if not record["ready"] and record["exitcode"] == 2:
            continue
        if not record["ready"] or record["exitcode"] != 0:
            raise RuntimeError(f"server {record['pid']} did not exit cleanly: {record['exitcode']}")
        if lsan:
            log = state / f"wineserver-sanitizer.log.{record['pid']}"
            if not log.is_file() or "LeakSanitizer: checking for leaks" not in log.read_text():
                raise RuntimeError(f"server {record['pid']} has no LSan exit-check evidence")
        checked += 1
    if not checked:
        raise RuntimeError("no instrumented wineserver acquired a prefix lock")
    print(f"PASS: {checked} actual wineserver PIDs exited cleanly" + (" after LSan checks" if lsan else " under TSan"))


def main():
    if sys.argv[1] in ("--audit", "--audit-tsan"):
        audit(Path(sys.argv[2]), sys.argv[1] == "--audit")
        return 0
    if sys.argv[1] == "--supervise":
        supervise(sys.argv[2], Path(sys.argv[3]), sys.argv[4], sys.argv[5:])
        return 0
    binary, state, *arguments = sys.argv[1:]
    state = Path(state)
    if any(arg.startswith(("-k", "--kill")) or arg in ("-w", "--wait", "-v", "--version", "-h", "--help")
           for arg in arguments):
        kill = any(arg.startswith(("-k", "--kill")) for arg in arguments)
        # Test teardown must not escalate a slow sanitizer exit to SIGKILL.
        arguments = ["-k2" if arg in ("-k", "--kill") else arg for arg in arguments]
        result = subprocess.run([binary, *arguments], timeout=45).returncode
        if kill and result == 0:
            result = subprocess.run([binary, "-w"], timeout=45).returncode
        return result
    token = uuid.uuid4().hex
    ready = state / f"ready-{token}.json"
    with (state / f"supervisor-{token}.stderr.log").open("w") as log:
        supervisor = subprocess.Popen([sys.executable, __file__, "--supervise", binary, str(state), token, *arguments],
                                      stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                      stderr=log, start_new_session=True)
    for _ in range(320):
        if ready.is_file():
            result = json.loads(ready.read_text())["result"]
            ready.unlink()
            return result
        if supervisor.poll() is not None:
            if ready.is_file():
                continue
            raise RuntimeError("sanitizer server supervisor exited before readiness")
        time.sleep(0.05)
    supervisor.terminate()
    try:
        supervisor.wait(timeout=12)
    except subprocess.TimeoutExpired:
        supervisor.kill()
        supervisor.wait(timeout=5)
    raise RuntimeError("sanitizer server startup timed out")


if __name__ == "__main__":
    sys.exit(main())
