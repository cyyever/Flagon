#!/usr/bin/env python3
"""Reject packaged PE modules whose hard DLL dependencies are missing.

Read the final runtime, including its actual API-set schema, without loading
Wine or modifying a prefix. Delay imports, export forwarders and dynamically
loaded plugins are outside this check; it verifies hard DLL imports, not the
availability or implementation of individual exported functions.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import struct


def unpack(data, offset, form):
    size = struct.calcsize('<' + form)
    if offset < 0 or offset + size > len(data):
        raise ValueError(f'truncated structure at {offset:#x}')
    return struct.unpack_from('<' + form, data, offset)


def dll_name(name):
    name = name.rstrip(' ').lower()
    return name if '.' in name else name + '.dll'


class PE:
    def __init__(self, data):
        self.data = data
        if data[:2] != b'MZ':
            raise ValueError('missing DOS header')
        offset, = unpack(data, 0x3c, 'I')
        if data[offset:offset + 4] != b'PE\0\0':
            raise ValueError('not a PE image')
        self.machine, count, _, _, _, optional_size, _ = unpack(data, offset + 4, 'HHIIIHH')
        optional = offset + 24
        magic, = unpack(data, optional, 'H')
        if magic not in (0x10b, 0x20b):
            raise ValueError(f'unsupported optional-header magic {magic:#x}')
        self.pointer_size = 8 if magic == 0x20b else 4
        directory_offset = 112 if magic == 0x20b else 96
        if optional_size < directory_offset:
            raise ValueError('truncated optional header')
        directories, = unpack(data, optional + directory_offset - 4, 'I')
        if directory_offset + directories * 8 > optional_size:
            raise ValueError('data directories exceed optional header')
        self.import_directory = ((0, 0) if directories < 2 else
                                 unpack(data, optional + directory_offset + 8, 'II'))
        self.header_size, = unpack(data, optional + 60, 'I')
        self.sections = []
        for index in range(count):
            section = optional + optional_size + index * 40
            name, virtual_size, rva, raw_size, raw_offset = unpack(data, section, '8sIIII')
            if raw_size and raw_offset + raw_size > len(data):
                raise ValueError('section exceeds file')
            self.sections.append((name.rstrip(b'\0'), rva, virtual_size, raw_offset, raw_size))

    def offset(self, rva, size=1):
        if 0 <= rva and rva + size <= min(self.header_size, len(self.data)):
            return rva
        for _, base, _, raw_offset, raw_size in self.sections:
            if base <= rva and rva + size <= base + raw_size:
                return raw_offset + rva - base
        raise ValueError(f'RVA {rva:#x} is not backed by {size} bytes')

    def string(self, rva):
        start = self.offset(rva)
        limit = min(self.header_size, len(self.data))
        for _, base, _, raw_offset, raw_size in self.sections:
            if base <= rva < base + raw_size:
                limit = raw_offset + raw_size
                break
        end = self.data.find(b'\0', start, limit)
        if end < 0:
            raise ValueError('unterminated import name')
        return self.data[start:end].decode('ascii')

    def imports(self):
        rva, size = self.import_directory
        if not rva and not size:
            return []
        if not rva or size < 20:
            raise ValueError('invalid import directory')
        result = set()
        for relative in range(0, size - 19, 20):
            lookup, stamp, chain, name, addresses = unpack(
                self.data, self.offset(rva + relative, 20), 'IIIII')
            if not any((lookup, stamp, chain, name, addresses)):
                return sorted(result)
            first, = unpack(self.data, self.offset(lookup or addresses, self.pointer_size),
                            'Q' if self.pointer_size == 8 else 'I')
            # Wine skips empty descriptors left behind by the linker too.
            if not first:
                continue
            result.add(dll_name(self.string(name)))
        raise ValueError('unterminated import directory')

    def api_sets(self):
        sections = [s for s in self.sections if s[0] == b'.apiset']
        if len(sections) != 1:
            raise ValueError('expected one .apiset section')
        _, _, _, offset, raw_size = sections[0]
        data = self.data[offset:offset + raw_size]
        version, size, _, count, entries, _, _ = unpack(data, 0, 'IIIIIII')
        if version != 6 or size > len(data) or size < 28:
            raise ValueError('invalid API-set v6 namespace')
        data = data[:size]

        def string(start, length):
            if length % 2 or start + length > len(data):
                raise ValueError('invalid API-set string')
            return data[start:start + length].decode('utf-16-le').lower()

        result = {}
        for index in range(count):
            _, name, length, hashed_length, values, value_count = unpack(
                data, entries + index * 24, 'IIIIII')
            if hashed_length > length:
                raise ValueError('invalid API-set hashed name')
            # Match Wine's get_apiset_entry: ignore the final version component.
            key = string(name, hashed_length)
            targets = []
            for value_index in range(value_count):
                _, host, host_length, target, target_length = unpack(
                    data, values + value_index * 20, 'IIIII')
                targets.append((string(host, host_length),
                                string(target, target_length) if target else None))
            if key in result:
                raise ValueError(f'duplicate API-set key {key}')
            result[key] = targets
        return result


def resolve_api_set(name, importer, schema):
    if not name.startswith(('api-', 'ext-')):
        return name, False
    key = name.split('.', 1)[0].rsplit('-', 1)[0]
    if key not in schema:
        # An unknown contract must exist as a real DLL; never blanket-skip it.
        return name, False
    values = schema[key]
    if not values:
        return None, True
    target = next((target for host, target in values[1:] if host == importer), values[0][1])
    return dll_name(target) if target else None, True


def audit(contents):
    report = {'runtime_contents': str(contents), 'architectures': {}, 'errors': []}
    for arch, machine in (('i386-windows', 0x14c), ('x86_64-windows', 0x8664)):
        directory = contents / 'Resources/Wine' / arch
        if not directory.is_dir():
            report['errors'].append(f'missing architecture directory: {directory}')
            continue
        modules = {}
        records = {}
        for path in sorted(directory.iterdir()):
            if not path.is_file():
                continue
            data = path.read_bytes()
            if not data.startswith(b'MZ'):
                continue
            try:
                pe = PE(data)
                if pe.machine != machine:
                    raise ValueError(f'wrong machine {pe.machine:#x}, expected {machine:#x}')
                if pe.pointer_size != (4 if machine == 0x14c else 8):
                    raise ValueError('optional-header format does not match machine')
                name = path.name.lower()
                if name in modules:
                    raise ValueError('duplicate case-insensitive module name')
                modules[name] = pe
                records[name] = {'sha256': hashlib.sha256(data).hexdigest(), 'imports': pe.imports()}
            except (ValueError, UnicodeError) as error:
                report['errors'].append(f'{arch}/{path.name}: {error}')
        try:
            schema = modules['apisetschema.dll'].api_sets()
        except (KeyError, ValueError, UnicodeError) as error:
            report['errors'].append(f'{arch}/apisetschema.dll: {error}')
            continue
        missing = []
        mapped = []
        edges = 0
        for importer, record in records.items():
            for name in record['imports']:
                edges += 1
                target, api_set = resolve_api_set(name, importer, schema)
                edge = {'importer': importer, 'import': name, 'target': target}
                if api_set:
                    mapped.append(edge)
                if target not in modules:
                    missing.append(edge)
                    report['errors'].append(f'{arch}/{importer}: missing {name}' +
                                            (f' (API-set target {target})' if api_set else ''))
        report['architectures'][arch] = {
            'module_count': len(records), 'hard_import_edges': edges,
            'api_set_contracts': len(schema), 'api_set_mappings': mapped,
            'missing': missing, 'modules': records,
        }
    report['status'] = 'FAIL' if report['errors'] else 'PASS'
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    app = Path(os.environ.get('FLAGON_APP_PATH', '/Applications/Flagon.app'))
    default = os.environ.get('FLAGON_RUNTIME_CONTENTS', app / 'Contents/Helpers/Game.app/Contents')
    parser.add_argument('--runtime-contents', type=Path, default=Path(default))
    parser.add_argument('--json', type=Path, help='Write the complete read-only audit evidence')
    args = parser.parse_args()
    report = audit(args.runtime_contents.resolve())
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report, indent=2) + '\n')
    for arch, evidence in report['architectures'].items():
        print(f"{arch}: {evidence['module_count']} PE modules, "
              f"{evidence['hard_import_edges']} hard imports, "
              f"{len(evidence['api_set_mappings'])} API-set mappings, "
              f"{len(evidence['missing'])} missing DLLs")
    for error in report['errors']:
        print(f'FAIL: {error}')
    print(f"{report['status']}: packaged PE hard-import closure")
    return bool(report['errors'])


if __name__ == '__main__':
    raise SystemExit(main())
