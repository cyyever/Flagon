#!/usr/bin/env python3
"""Reuse a Wine configuration only when its complete declared inputs match.

All file contents are read on every invocation; mtimes and git HEAD never serve
as cache keys. The state contains digests only, not command/environment values.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess
import sys
import tempfile

SCHEMA = 1
TOOLS = ("sh", "bash", "make", "ccache", "cpp", "ld", "ar", "nm", "ranlib", "strip",
         "pkg-config", "flex", "bison", "perl", "m4", "autoconf", "autoheader", "autom4te",
         "autoreconf", "fontforge", "rsvg-convert", "rsvg", "convert", "icotool", "msgfmt",
         "wayland-scanner", "readelf", "otool", "xcrun")


class Fingerprint:
    def __init__(self):
        self.digest = hashlib.sha256()
        self.contents = {}
        self.directories = set()

    def add(self, value):
        data = str(value).encode("utf-8", "surrogateescape")
        self.digest.update(len(data).to_bytes(8, "big"))
        self.digest.update(data)

    def file(self, path):
        resolved = path.resolve(strict=True)
        if resolved not in self.contents:
            digest = hashlib.sha256()
            with resolved.open("rb") as source:
                for block in iter(lambda: source.read(1024 * 1024), b""):
                    digest.update(block)
            self.contents[resolved] = digest.hexdigest()
        return self.contents[resolved]

    def tree(self, path, ancestors=()):
        self.add(path)
        info = path.lstat()
        self.add(stat.S_IMODE(info.st_mode))
        if path.is_symlink():
            self.add("symlink")
            self.add(os.readlink(path))
            if not path.exists():
                self.add("dangling")
                return
        resolved = path.resolve(strict=True)
        self.add(resolved)
        if path.is_dir():
            self.add("directory")
            if resolved in self.directories:
                self.add("already visited")
                return
            self.directories.add(resolved)
            for child in sorted(path.iterdir()):
                self.tree(child, (*ancestors, resolved))
        elif path.is_file():
            self.add("file")
            self.add(self.file(path))
        else:
            raise RuntimeError(f"Unsupported configuration input: {path}")


def configuration_sources(source):
    required = ("configure", "configure.ac", "aclocal.m4", "VERSION", "include/config.h.in",
                "tools/config.guess", "tools/config.sub", "tools/makedep.c")
    paths = {source / name for name in required}
    # Makefile additions/removals are inputs even when not yet committed.
    for directory, names, files in os.walk(source):
        names[:] = [name for name in names if name not in (".git", "build", "autom4te.cache")]
        for name in files:
            if name == "Makefile.in" or name.endswith(".m4"):
                paths.add(Path(directory) / name)
    # makedep's source header dependencies participate in configure's output step.
    paths.update((source / "tools").glob("*.h"))
    return sorted(paths)


def tool_inputs(fingerprint, search_path, names=TOOLS):
    # Record every available executable name/target, including newly installed
    # optional tools that an existing configure script may start detecting.
    for directory in search_path.split(os.pathsep):
        path = Path(directory)
        fingerprint.add(path)
        if not path.is_dir():
            fingerprint.add("missing")
            continue
        for child in sorted(path.iterdir()):
            if child.is_file() and os.access(child, os.X_OK):
                fingerprint.add(child.name)
                fingerprint.add(child.resolve())
    seen = set()
    for name in names:
        found = shutil.which(name, path=search_path)
        fingerprint.add((name, found))
        if not found:
            continue
        tool = Path(found)
        fingerprint.tree(tool)
        resolved = tool.resolve()
        # Homebrew tools use adjacent libraries and script modules. Hash the
        # resolved package, not just its launch script or version string.
        parts = resolved.parts
        if "Cellar" in parts:
            index = parts.index("Cellar")
            package = Path(*parts[:index + 3])
            if package not in seen:
                seen.add(package)
                fingerprint.tree(package)


def output_hashes(outputs):
    fingerprint = Fingerprint()
    result = {}
    for path in outputs:
        if not path.is_file():
            raise RuntimeError(f"Missing Wine configuration output: {path}")
        result[str(path)] = fingerprint.file(path)
    return result


def settle_source_times(sources, outputs):
    """Keep content-verified sources from looking newer than outputs to make.

    Generator bootstraps rewrite configure and config.h.in with identical
    content. Make would then run config.status --recheck outside the explicit
    configure environment (for example without PKG_CONFIG_LIBDIR).
    """
    oldest = min(path.stat().st_mtime_ns for path in outputs)
    for path in sources:
        info = path.stat()
        if info.st_mtime_ns > oldest:
            os.utime(path, ns=(info.st_atime_ns, oldest))


def write_state(stamp, state):
    with tempfile.NamedTemporaryFile(mode="w", dir=stamp.parent, prefix=stamp.name, delete=False) as output:
        json.dump(state, output, sort_keys=True)
        output.write("\n")
        temporary = Path(output.name)
    try:
        os.replace(temporary, stamp)
    finally:
        temporary.unlink(missing_ok=True)


def record_makefile(stamp, makefile):
    """Accept only makedep's graph update after make completed successfully."""
    try:
        state = json.loads(stamp.read_text())
        if state["schema"] != SCHEMA or str(makefile) not in state["outputs"]:
            raise RuntimeError("Invalid Wine configuration state")
        outputs = output_hashes([Path(path) for path in state["outputs"]])
        for path, digest in outputs.items():
            if path != str(makefile) and digest != state["outputs"][path]:
                raise RuntimeError(f"Configuration output changed during make: {path}")
        if outputs != state["outputs"]:
            state["outputs"] = outputs
            write_state(stamp, state)
    except (OSError, ValueError, KeyError, TypeError, RuntimeError) as error:
        stamp.unlink(missing_ok=True)
        raise RuntimeError("Cannot retain Wine configuration after make") from error


def run_cached(source, trees, search_path, outputs, stamp, cwd, command, *, tool_names=TOOLS, reset_command=()):
    fingerprint = Fingerprint()
    fingerprint.add(SCHEMA)
    fingerprint.add(Path(__file__).read_bytes())
    fingerprint.add(platform.uname())
    fingerprint.add(cwd.resolve())
    for argument in command:
        fingerprint.add(argument)
    for tree in trees:
        fingerprint.tree(tree)
    tool_inputs(fingerprint, search_path, tool_names)
    sources = configuration_sources(source)
    for path in sources:
        fingerprint.tree(path)
    expected = fingerprint.digest.hexdigest()
    build_inputs = expected
    state = {}
    try:
        state = json.loads(stamp.read_text())
        if (state["schema"] == SCHEMA and state["inputs"] == expected
                and state["outputs"] == output_hashes(outputs)):
            print("Wine configure inputs and outputs unchanged; reusing configuration.", flush=True)
            settle_source_times(sources, outputs)
            return False
    except (OSError, ValueError, KeyError, TypeError, RuntimeError):
        state = {}
    # Interrupted/failed configure must never leave a previously valid state.
    stamp.unlink(missing_ok=True)
    # Wine make does not track changed compiler/linker command lines. Templates
    # can alter EXTRADEFS or EXTRADLLFLAGS too, so every miss must clean first.
    if reset_command and (cwd / "Makefile").is_file():
        print("Wine configuration contract changed or unrecorded; cleaning old objects.", flush=True)
        subprocess.run(reset_command, cwd=cwd, check=True)
    print("Wine configure inputs changed or state missing; configuring.", flush=True)
    subprocess.run(command, cwd=cwd, check=True)
    state = {"schema": SCHEMA, "inputs": expected, "build_inputs": build_inputs,
             "outputs": output_hashes(outputs)}
    write_state(stamp, state)
    return True


def main():
    if sys.argv[1:2] == ["--record-makefile"]:
        parser = argparse.ArgumentParser()
        parser.add_argument("--record-makefile", required=True, type=Path, dest="stamp")
        parser.add_argument("makefile", type=Path)
        args = parser.parse_args()
        record_makefile(args.stamp, args.makefile)
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--tree", action="append", type=Path, default=[])
    parser.add_argument("--tool-path", required=True)
    parser.add_argument("--output", action="append", required=True, type=Path)
    parser.add_argument("--stamp", required=True, type=Path)
    parser.add_argument("--cwd", required=True, type=Path)
    parser.add_argument("--reset-arg", action="append", default=[])
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("missing configure command")
    run_cached(args.source, args.tree, args.tool_path, args.output, args.stamp, args.cwd, command,
               reset_command=args.reset_arg)


if __name__ == "__main__":
    main()
