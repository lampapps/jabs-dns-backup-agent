"""image_check.py: finds ext filesystems that were copied while mounted read-write."""
import gzip
import os
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import image_check  # noqa: E402

SECTOR = 512
EXT_START = 2048
EXT_SECTORS = 4096


def superblock(recover):
    block = bytearray(1024)
    struct.pack_into("<H", block, 56, image_check.EXT_MAGIC)
    struct.pack_into("<I", block, 96, 0x2C2 | (image_check.INCOMPAT_RECOVER if recover else 0))
    return bytes(block)


def mbr(entries):
    sector = bytearray(SECTOR)
    for index, (kind, start, count) in enumerate(entries):
        struct.pack_into("<B3xBxxxII", sector, 446 + 16 * index, 0, kind, start, count)
    sector[510:512] = b"\x55\xaa"
    return bytes(sector)


def disk(partition_table, filesystems):
    data = bytearray(partition_table.ljust((EXT_START + EXT_SECTORS) * SECTOR, b"\0"))
    for start, recover in filesystems:
        data[start * SECTOR + 1024:start * SECTOR + 2048] = superblock(recover)
    return bytes(data)


def gpt(entries):
    """A protective MBR, a GPT header at LBA 1 and a 128-entry table at LBA 2."""
    header = bytearray(SECTOR)
    header[:8] = image_check.GPT_SIGNATURE
    struct.pack_into("<QII", header, 72, 2, 128, 128)
    table = bytearray(128 * 128)
    for index, (first, last) in enumerate(entries):
        table[index * 128:index * 128 + 16] = b"\x01" * 16
        struct.pack_into("<QQ", table, index * 128 + 32, first, last)
    return mbr([(image_check.GPT_PROTECTIVE_TYPE, 1, 0xFFFFFFFF)]) + bytes(header) + bytes(table)


class ImageCheckTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def image(self, data):
        path = os.path.join(self.tmp.name, "disk.img.gz")
        with gzip.open(path, "wb") as handle:
            handle.write(data)
        return path

    def test_a_clean_ext_partition_passes(self):
        path = self.image(disk(mbr([(0x0C, 1, 1000), (0x83, EXT_START, EXT_SECTORS)]), [(EXT_START, False)]))
        status, message = image_check.check(path)
        self.assertEqual((status, message), (0, "ext filesystems clean: partition 2"))

    def test_a_filesystem_that_needs_recovery_fails(self):
        path = self.image(disk(mbr([(0x0C, 1, 1000), (0x83, EXT_START, EXT_SECTORS)]), [(EXT_START, True)]))
        status, message = image_check.check(path)
        self.assertEqual(status, 1)
        self.assertIn("partition 2", message)
        self.assertIn("journal needs recovery", message)

    def test_gpt_partitions_are_read(self):
        table = gpt([(EXT_START, EXT_START + EXT_SECTORS - 1)])
        status, message = image_check.check(self.image(disk(table, [(EXT_START, True)])))
        self.assertEqual(status, 1)
        self.assertIn("partition 1", message)

    def test_an_image_without_an_ext_filesystem_is_unchecked_not_failed(self):
        status, message = image_check.check(self.image(disk(mbr([(0x0C, 1, 1000)]), [])))
        self.assertEqual(status, 3)
        self.assertIn("no ext filesystem", message)
        status, message = image_check.check(self.image(b"not a disk"))
        self.assertEqual(status, 3)

    def test_a_file_that_is_not_gzip_is_unchecked(self):
        path = os.path.join(self.tmp.name, "plain")
        with open(path, "wb") as handle:
            handle.write(b"x" * 2000)
        self.assertEqual(image_check.check(path)[0], 3)

    def test_the_command_line_prints_the_reason_and_exits_with_the_status(self):
        path = self.image(disk(mbr([(0x83, EXT_START, EXT_SECTORS)]), [(EXT_START, True)]))
        result = subprocess.run([sys.executable, os.path.join(ROOT, "image_check.py"), path], capture_output=True, text=True,
                                check=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("journal needs recovery", result.stdout)


if __name__ == "__main__":
    unittest.main()
