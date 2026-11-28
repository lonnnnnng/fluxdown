#!/usr/bin/env python3
"""作者: long。直接检查实际 ELF/ZIP 数据，禁止以构建参数代替最终产物的 16 KiB 验证。"""
import argparse
import hashlib
import json
import pathlib
import struct
import sys
import zipfile

PAGE = 16384


def inspect_elf(data):
    if data[:6] != b'\x7fELF\x02\x01':
        raise ValueError('expected little-endian ELF64')
    offset = struct.unpack_from('<Q', data, 32)[0]
    size, count = struct.unpack_from('<HH', data, 54)
    if size < 56 or not count:
        raise ValueError('invalid program header table')
    segments = []
    for index in range(count):
        kind, _, file_offset, address, _, file_size, _, align = struct.unpack_from('<IIQQQQQQ', data, offset + size * index)
        if kind == 1:
            segments.append({'offset': file_offset, 'address': address, 'alignment': align,
                'passed': align >= PAGE and align % PAGE == 0 and (file_offset - address) % PAGE == 0
                    and file_offset + file_size <= len(data)})
    return {'load_segments': segments, 'elf_passed': bool(segments) and all(segment['passed'] for segment in segments)}


def inspect(path):
    raw = path.read_bytes()
    libraries = []
    if path.suffix == '.so':
        libraries.append({'name': path.name, **inspect_elf(raw), 'zip_passed': True})
    else:
        with zipfile.ZipFile(path) as archive:
            for item in archive.infolist():
                if not item.filename.endswith('.so') or not any(f'/{abi}/' in '/' + item.filename for abi in ('arm64-v8a', 'x86_64')):
                    continue
                name_length, extra_length = struct.unpack_from('<HH', raw, item.header_offset + 26)
                data_offset = item.header_offset + 30 + name_length + extra_length
                # 作者: long
                # AAB 是发布输入而非直接安装 APK，只查 ELF；APK 的未压缩 so 必须同时满足 ZIP 对齐。
                zip_passed = path.suffix == '.aab' or item.compress_type != zipfile.ZIP_STORED or data_offset % PAGE == 0
                libraries.append({'name': item.filename, **inspect_elf(archive.read(item)),
                    'zip_data_offset': data_offset, 'compression': item.compress_type, 'zip_passed': zip_passed})
    passed = bool(libraries) and all(item['elf_passed'] and item['zip_passed'] for item in libraries)
    return {'file': str(path), 'sha256': hashlib.sha256(raw).hexdigest(), 'passed': passed, 'libraries': libraries}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('artifact', type=pathlib.Path)
    parser.add_argument('--json', type=pathlib.Path)
    args = parser.parse_args()
    report = inspect(args.artifact)
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report, indent=2) + '\n')
    for item in report['libraries']:
        print(f"{'PASS' if item['elf_passed'] and item['zip_passed'] else 'FAIL'} {item['name']} "
              f"ELF={[hex(segment['alignment']) for segment in item['load_segments']]} ZIP={item['zip_passed']}")
    print(f"SHA-256 {report['sha256']}")
    return 0 if report['passed'] else 1


if __name__ == '__main__':
    sys.exit(main())
