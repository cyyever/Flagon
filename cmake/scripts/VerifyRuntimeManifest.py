#!/usr/bin/env python3
"""Verify a sealed runtime payload; CLI argument is Game.app/Contents.

Call only during packaging, installation or diagnostics, not on every launch.
MacOS/wine is hashed without its signature, using codesign on a temporary copy;
all other file bytes (including native signatures) are part of runtimeID.
Validate the outer application signature separately with codesign --verify.
"""

import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_manifest(contents):
    contents = Path(contents).resolve()
    manifest_path = contents / "Resources/RuntimeManifest.plist"
    manifest = plistlib.loads(manifest_path.read_bytes())
    require(type(manifest["schema"]) is int and manifest["schema"] == 1, "Unsupported runtime schema")
    require(manifest["entrypoints"] == {"wine": "MacOS/wine", "wineserver": "Helpers/wineserver"}, "Invalid entry points")
    require(set(manifest["components"]) == {"wine", "mullion", "dxvk", "kosmickrisp"}, "Missing runtime components")
    require(all(isinstance(commit, str) and len(commit) == 40 and all(c in "0123456789abcdef" for c in commit)
                for commit in manifest["components"].values()), "Invalid component revision")
    require(set(manifest["wineVersion"]) == {"major", "minor", "patch", "preRelease", "build"}, "Invalid Wine version")
    require(isinstance(manifest["buildType"], str) and manifest["buildType"], "Missing build type")
    require(all(type(manifest["wineVersion"][part]) is int and manifest["wineVersion"][part] >= 0
                for part in ("major", "minor", "patch")), "Invalid Wine version numbers")
    require(all(isinstance(manifest["wineVersion"][part], str) for part in ("preRelease", "build")), "Invalid Wine version strings")
    records = []
    for path in sorted(contents.rglob("*"), key=lambda p: p.relative_to(contents).as_posix()):
        relative = path.relative_to(contents).as_posix()
        if relative == "Resources/RuntimeManifest.plist" or relative.split("/")[0] == "_CodeSignature":
            continue
        if path.is_symlink():
            target = os.readlink(path)
            require(not os.path.isabs(target), f"Absolute payload link: {relative} -> {target}")
            require(path.exists() and path.resolve().is_relative_to(contents), f"Escaping/dangling link: {relative}")
            records.append(f"L {target} {relative}\n")
        elif path.is_file():
            if relative == "MacOS/wine":
                # Bundle signing rewrites this executable's resource seal.
                with tempfile.TemporaryDirectory(prefix="flagon-manifest-") as temporary:
                    normalized = Path(temporary) / "wine"
                    shutil.copyfile(path, normalized)
                    subprocess.run(["/usr/bin/codesign", "--remove-signature", str(normalized)], check=True)
                    digest = hashlib.sha256(normalized.read_bytes()).hexdigest()
            else:
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
            records.append(f"F {digest} {relative}\n")
    actual = hashlib.sha256("".join(records).encode()).hexdigest()
    require(actual == manifest["runtimeID"], f"Payload ID mismatch: {actual} != {manifest['runtimeID']}")
    for entry in manifest["entrypoints"].values():
        path = contents / entry
        require(path.is_file() and not path.is_symlink() and os.access(path, os.X_OK), f"Invalid executable entry point: {entry}")
    return actual


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: VerifyRuntimeManifest.py Game.app/Contents")
    print(verify_manifest(sys.argv[1]))
