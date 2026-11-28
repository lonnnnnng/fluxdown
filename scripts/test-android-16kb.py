#!/usr/bin/env python3
"""作者: long。覆盖 ELF 加载段和 APK ZIP 的两种独立对齐故障。"""
import importlib.util
import pathlib
import struct
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location('alignment', pathlib.Path(__file__).with_name('verify-android-16kb.py'))
alignment = importlib.util.module_from_spec(spec)
spec.loader.exec_module(alignment)


def elf(align=16384, address=0):
    data = bytearray(120)
    data[:6] = b'\x7fELF\x02\x01'
    struct.pack_into('<Q', data, 32, 64)
    struct.pack_into('<HH', data, 54, 56, 1)
    struct.pack_into('<IIQQQQQQ', data, 64, 1, 5, 0, address, 0, 120, 120, align)
    return bytes(data)


class AlignmentTests(unittest.TestCase):
    def test_load_alignment(self):
        self.assertTrue(alignment.inspect_elf(elf())['elf_passed'])
        self.assertTrue(alignment.inspect_elf(elf(65536))['elf_passed'])
        self.assertFalse(alignment.inspect_elf(elf(4096))['elf_passed'])

    def test_alignment_header_alone_cannot_fix_segment_offsets(self):
        self.assertFalse(alignment.inspect_elf(elf(address=4096))['elf_passed'])

    def test_truncated_segment_is_rejected(self):
        data = bytearray(elf())
        struct.pack_into('<Q', data, 64 + 32, 121)
        self.assertFalse(alignment.inspect_elf(data)['elf_passed'])

    def test_empty_load_table_is_rejected(self):
        data = bytearray(elf())
        struct.pack_into('<I', data, 64, 2)
        self.assertFalse(alignment.inspect_elf(data)['elf_passed'])

    def test_apk_zip_alignment_and_aab_scope(self):
        with tempfile.TemporaryDirectory() as directory:
            for suffix, compressed, aligned, expected in [
                ('.apk', False, True, True),
                ('.apk', False, False, False),
                ('.apk', True, False, True),
                ('.aab', False, False, True),
            ]:
                path = pathlib.Path(directory) / ('test' + suffix)
                item = zipfile.ZipInfo('lib/arm64-v8a/libtest.so')
                if aligned:
                    padding = 16384 - (30 + len(item.filename.encode()))
                    item.extra = struct.pack('<HH', 0xcafe, padding - 4) + bytes(padding - 4)
                item.compress_type = zipfile.ZIP_DEFLATED if compressed else zipfile.ZIP_STORED
                with zipfile.ZipFile(path, 'w') as archive:
                    archive.writestr(item, elf())
                self.assertEqual(alignment.inspect(path)['passed'], expected)

    def test_empty_archive_cannot_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / 'empty.apk'
            with zipfile.ZipFile(path, 'w'):
                pass
            self.assertFalse(alignment.inspect(path)['passed'])


if __name__ == '__main__':
    unittest.main()
