#!/usr/bin/env python3
"""Host-only packaging tests: compile tiny fixtures, never load their libraries."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(command, *, success=True):
    result = subprocess.run([str(x) for x in command], capture_output=True, text=True)
    if success and result.returncode:
        raise AssertionError(f"{command}\n{result.stdout}\n{result.stderr}")
    if not success and not result.returncode:
        raise AssertionError(f"Unexpected success: {command}")
    return result


class PE:
    def __init__(self, path):
        self.data = path.read_bytes()
        assert self.data[:2] == b"MZ"
        self.offset = self.u32(60)
        assert self.data[self.offset:self.offset + 4] == b"PE\0\0"
        self.machine, count = struct.unpack_from("<HH", self.data, self.offset + 4)
        symbols, self.symbol_count = struct.unpack_from("<II", self.data, self.offset + 12)
        optional_size = self.u16(self.offset + 20)
        optional = self.offset + 24
        self.is64 = self.u16(optional) == 0x20B
        self.directory_offset = optional + (112 if self.is64 else 96)
        self.directories = [struct.unpack_from("<II", self.data, self.directory_offset + i * 8)
                            for i in range(16)]
        strings = b""
        if symbols:
            start = symbols + self.symbol_count * 18
            strings = self.data[start:start + self.u32(start)]
        self.sections = []
        for index in range(count):
            start = optional + optional_size + index * 40
            name = self.data[start:start + 8].split(b"\0")[0]
            if name.startswith(b"/"):
                name = strings[int(name[1:]):].split(b"\0")[0]
            size, rva, raw_size, raw_offset = struct.unpack_from("<IIII", self.data, start + 8)
            self.sections.append((name.decode(), size, rva, raw_size, raw_offset))

    def u16(self, offset):
        return struct.unpack_from("<H", self.data, offset)[0]

    def u32(self, offset):
        return struct.unpack_from("<I", self.data, offset)[0]

    def offset_for(self, rva):
        for _, size, start, raw_size, raw_offset in self.sections:
            if start <= rva < start + max(size, raw_size):
                return raw_offset + rva - start
        raise AssertionError(f"Unmapped RVA {rva:#x}")

    def string(self, rva):
        return self.data[self.offset_for(rva):].split(b"\0")[0].decode()

    def exports(self):
        rva, size = self.directories[0]
        if not rva:
            return []
        offset = self.offset_for(rva)
        ordinal_base, functions, names, function_rva, name_rva, ordinal_rva = struct.unpack_from(
            "<IIIIII", self.data, offset + 16)
        # Empty export-name tables use zero array RVAs, including Wine's
        # ordinal-only exports. Do not dereference arrays with a zero count.
        if not functions:
            assert names == 0
            return []
        named = {}
        for index in range(names):
            ordinal = self.u16(self.offset_for(ordinal_rva) + index * 2)
            named[ordinal] = self.string(self.u32(self.offset_for(name_rva) + index * 4))
        result = []
        for index in range(functions):
            address = self.u32(self.offset_for(function_rva) + index * 4)
            target = self.string(address) if rva <= address < rva + size else address
            result.append((ordinal_base + index, named.get(index), target))
        return result

    def imports(self):
        rva, _ = self.directories[1]
        if not rva:
            return []
        result = []
        position = self.offset_for(rva)
        width = 8 if self.is64 else 4
        while any(self.data[position:position + 20]):
            lookup, _, _, name, address = struct.unpack_from("<IIIII", self.data, position)
            cursor = self.offset_for(lookup or address)
            symbols = []
            while True:
                value = int.from_bytes(self.data[cursor:cursor + width], "little")
                if not value:
                    break
                symbols.append(("ordinal", value & 0xFFFF) if value >> (width * 8 - 1)
                               else ("name", self.string(value + 2)))
                cursor += width
            result.append((self.string(name), symbols))
            position += 20
        return result

    def runtime_sections(self):
        return {name: (size, rva, raw_size,
                       hashlib.sha256(self.data[offset:offset + raw_size]).hexdigest())
                for name, size, rva, raw_size, offset in self.sections
                if not name.startswith((".debug", ".zdebug", ".stab"))}


def check_pe(before, after):
    old, new = PE(before), PE(after)
    assert new.machine == old.machine
    assert new.imports() == old.imports()
    assert new.exports() == old.exports()
    assert new.runtime_sections() == old.runtime_sections()
    assert new.directories == old.directories
    assert new.data[:new.offset] == old.data[:old.offset]
    assert old.symbol_count > 0 and new.symbol_count == 0
    assert len(new.data) < len(old.data)
    return {"bytes_before": len(old.data), "bytes_after": len(new.data),
            "exports": new.exports(), "imports": new.imports()}


def macho_sections(path):
    data = path.read_bytes()
    assert data[:4] == b"\xcf\xfa\xed\xfe"
    count = struct.unpack_from("<I", data, 16)[0]
    position = 32
    sections = {}
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, position)
        if command == 25:
            section_count = struct.unpack_from("<I", data, position + 64)[0]
            for index in range(section_count):
                start = position + 72 + index * 80
                name = data[start:start + 16].split(b"\0")[0]
                segment = data[start + 16:start + 32].split(b"\0")[0]
                address, length, offset = struct.unpack_from("<QQI", data, start + 32)
                flags = struct.unpack_from("<I", data, start + 64)[0]
                contents = b"" if flags & 255 in (1, 12, 18) else data[offset:offset + length]
                if segment not in (b"__DWARF", b"__LINKEDIT"):
                    sections[(segment, name)] = (address, length, hashlib.sha256(contents).hexdigest())
        position += size
    return sections


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cmake", default=shutil.which("cmake"))
    parser.add_argument("--llvm-bin", type=Path, default=ROOT / "vendor/llvm23/bin")
    parser.add_argument("--native-clang", type=Path,
                        default=Path("/Library/Developer/CommandLineTools/usr/bin/clang"))
    parser.add_argument("--native-strip", type=Path,
                        default=Path("/Library/Developer/CommandLineTools/usr/bin/strip"))
    args = parser.parse_args()
    build = ROOT / "build"
    build.mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="package-stripping-", dir=build))
    originals = work / "originals"
    originals.mkdir()
    (work / "provider.c").write_text("__declspec(dllexport) int dependency(int x) { return x * 2; }\n")
    (work / "api.c").write_text(
        "__declspec(dllimport) int dependency(int);\n"
        "__declspec(noinline) int helper(int x) { return x + 3; }\n"
        "__declspec(dllexport) int api(int x) { return helper(x) + dependency(x); }\n")
    (work / "exports.def").write_text("EXPORTS\n api @7\n")
    pe_originals = []
    for arch, target, emulation in [("x64", "x86_64-w64-windows-gnu", "i386pep"),
                                    ("x86", "i686-w64-windows-gnu", "i386pe")]:
        provider = originals / f"provider-{arch}.dll"
        import_lib = originals / f"provider-{arch}.dll.a"
        for source in ("provider", "api"):
            run([args.llvm_bin / "clang", "--no-default-config", f"--target={target}",
                 "-O1", "-g", "-fno-stack-protector", "-c", work / f"{source}.c",
                 "-o", originals / f"{source}-{arch}.o"])
        common = [args.llvm_bin / "ld.lld", "-m", emulation, "--dll", "--entry=",
                  "--no-insert-timestamp", "--no-gc-sections"]
        run([*common, "-o", provider, originals / f"provider-{arch}.o",
             f"--out-implib={import_lib}"])
        binary = originals / f"api-{arch}.dll"
        run([*common, "-o", binary, originals / f"api-{arch}.o", import_lib, work / "exports.def"])
        data = bytearray(binary.read_bytes())
        assert struct.unpack_from("<I", data, 60)[0] >= 96
        data[64:81] = b"Wine builtin DLL\0"
        binary.write_bytes(data)
        assert PE(binary).exports() and PE(binary).imports()
        pe_originals.append(binary)
    # A present export directory may have no functions or names. Verify empty
    # tables directly rather than ignoring an inspection command failure.
    empty_exports = originals / "empty-exports.dll"
    fixture = PE(pe_originals[0])
    data = bytearray(fixture.data)
    export_offset = fixture.offset_for(fixture.directories[0][0])
    struct.pack_into("<IIIII", data, export_offset + 20, 0, 0, 0, 0, 0)
    empty_exports.write_bytes(data)
    assert PE(empty_exports).exports() == []
    pe_originals.append(empty_exports)
    # Wine also has ordinal-only DLLs (including holes in the function table)
    # whose zero name/ordinal-table RVAs currently trip llvm-readobj.
    ordinal_exports = originals / "ordinal-exports.dll"
    data = bytearray(fixture.data)
    struct.pack_into("<I", data, export_offset + 24, 0)
    struct.pack_into("<II", data, export_offset + 32, 0, 0)
    ordinal_exports.write_bytes(data)
    assert PE(ordinal_exports).exports()[0][1] is None
    pe_originals.append(ordinal_exports)
    # The safety policy must preserve any opaque certificate-bearing image;
    # cryptographic trust verification is intentionally not a stripping step.
    security = originals / "certificate-bearing.dll"
    data = bytearray(pe_originals[0].read_bytes())
    security_offset = (len(data) + 7) & ~7
    data.extend(b"\0" * (security_offset - len(data)))
    certificate = struct.pack("<IHH", 8, 0x200, 2)
    data.extend(certificate)
    directory = PE(pe_originals[0]).directory_offset + 4 * 8
    struct.pack_into("<II", data, directory, security_offset, len(certificate))
    security.write_bytes(data)
    protected = originals / "d3dcompiler_47.dll"
    shutil.copyfile(pe_originals[0], protected)
    native = originals / "native.dylib"
    (work / "native.c").write_text(
        "__attribute__((noinline)) int helper(int x) { return x + 3; }\n"
        "__attribute__((visibility(\"default\"))) int api(int x) { return helper(x); }\n")
    run([args.native_clang, "-dynamiclib", "-g", "-O0", "-fvisibility=hidden",
         work / "native.c", "-o", native])
    hashes = {p: digest(p) for p in originals.iterdir() if p.is_file()}

    def package(name, enabled, pe_files, native_files, *, success=True):
        directory = work / name
        directory.mkdir()
        copies = {}
        for source in pe_files + native_files:
            target = directory / source.name
            shutil.copyfile(source, target)
            copies[source] = target
        script = work / f"{name}.cmake"
        quote = lambda value: f"[==[{value}]==]"
        script.write_text(
            "cmake_minimum_required(VERSION 3.30)\n"
            f"set(STRIP_ARTIFACTS {'TRUE' if enabled else 'FALSE'})\n"
            f"set(PE_STRIP_EXECUTABLE {quote(args.llvm_bin / 'llvm-strip')})\n"
            f"set(NATIVE_STRIP_EXECUTABLE {quote(args.native_strip)})\n"
            f"include({quote(ROOT / 'cmake/scripts/StripArtifacts.cmake')})\n"
            f"flagon_strip_release_files(COPY_ROOT {quote(directory)}\n"
            " PE_FILES " + " ".join(quote(copies[p]) for p in pe_files) + "\n"
            " NATIVE_FILES " + " ".join(quote(copies[p]) for p in native_files) + ")\n")
        result = run([args.cmake, "-P", script], success=success)
        (work / f"{name}.log").write_text(result.stdout + result.stderr)
        return copies

    selected = pe_originals + [security, protected]
    disabled = package("policy-disabled", False, selected, [native])
    assert all(digest(target) == hashes[source] for source, target in disabled.items())
    released = package("release", True, selected, [native])
    measurements = {source.name: check_pe(source, released[source]) for source in pe_originals}
    for source in (security, protected):
        assert digest(released[source]) == hashes[source]
    assert native.stat().st_size > released[native].stat().st_size
    assert macho_sections(native) == macho_sections(released[native])
    assert run(["/usr/bin/nm", "-g", native]).stdout == run(["/usr/bin/nm", "-g", released[native]]).stdout
    before_libs = run(["/usr/bin/otool", "-L", native]).stdout.splitlines()[1:]
    after_libs = run(["/usr/bin/otool", "-L", released[native]]).stdout.splitlines()[1:]
    assert before_libs == after_libs
    archive = originals / "not-a-runtime.a"
    run([args.llvm_bin / "llvm-ar", "rcs", archive, originals / "provider-x64.o"])
    archive_hash = digest(archive)
    rejected = package("reject-archive", True, [], [archive], success=False)
    assert digest(rejected[archive]) == archive_hash
    assert all(digest(path) == expected for path, expected in hashes.items())
    result = {"status": "PASS", "pe": measurements, "policy_disabled_bytes_unchanged": True,
              "certificate_and_47_unchanged": True, "native_sections_and_exports_unchanged": True,
              "archives_rejected_unchanged": True, "original_outputs_unchanged": True,
              "runtime_execution_performed": False, "artifacts": str(work)}
    (work / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
