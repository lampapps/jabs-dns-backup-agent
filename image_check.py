#!/usr/bin/env python3
"""Tells whether the ext2/3/4 filesystems inside a gzipped SD card image were cleanly unmounted or remounted read-only.

Usage: image_check.py IMAGE.gz

A filesystem that was copied while mounted read-write has its journal marked "needs recovery": it is only
crash-consistent, and a restored card replays the journal at boot. Exit status 0: every ext filesystem is clean
(the partitions are listed on stdout); 1: one needs recovery (the reason is printed); 3: no ext filesystem could be
read, so nothing was checked (the reason is printed).
"""
import gzip
import struct
import sys
from typing import Iterator, List, Tuple

SECTOR = 512
EXT_MAGIC = 0xEF53
INCOMPAT_RECOVER = 0x4
GPT_SIGNATURE = b"EFI PART"
GPT_PROTECTIVE_TYPE = 0xEE


def mbr_partitions(sector0: bytes) -> List[Tuple[int, int]]:
    """(first sector, sectors) of each MBR partition entry that is in use."""
    if sector0[510:512] != b"\x55\xaa":
        return []
    found = []
    for index in range(4):
        entry = sector0[446 + 16 * index:462 + 16 * index]
        kind, start, count = entry[4], *struct.unpack_from("<II", entry, 8)
        if kind and kind != GPT_PROTECTIVE_TYPE and count:
            found.append((start, count))
    return found


def gpt_partitions(header: bytes, entries: bytes) -> List[Tuple[int, int]]:
    """(first sector, sectors) of each GPT entry in use; HEADER is the GPT header sector."""
    count, size = struct.unpack_from("<II", header, 80)
    found = []
    for index in range(min(count, len(entries) // max(size, 1))):
        entry = entries[index * size:(index + 1) * size]
        if len(entry) < 48 or not any(entry[:16]):
            continue
        first, last = struct.unpack_from("<QQ", entry, 32)
        found.append((first, last - first + 1))
    return found


def read_at(stream: gzip.GzipFile, position: int, length: int) -> bytes:
    """LENGTH bytes at POSITION; the stream is only ever read forward when POSITION is ahead of it."""
    stream.seek(position)
    return stream.read(length)


def partitions(stream: gzip.GzipFile) -> List[Tuple[int, int]]:
    """The partitions of the image, in disk order."""
    sector0 = read_at(stream, 0, SECTOR)
    found = mbr_partitions(sector0)
    if not found and sector0[510:512] == b"\x55\xaa":
        header = read_at(stream, SECTOR, SECTOR)
        if header[:8] == GPT_SIGNATURE:
            table, = struct.unpack_from("<Q", header, 72)
            count, size = struct.unpack_from("<II", header, 80)
            found = gpt_partitions(header, read_at(stream, table * SECTOR, count * size))
    return sorted(found)


def ext_superblocks(stream: gzip.GzipFile) -> Iterator[Tuple[int, int]]:
    """(partition number, incompatible-feature flags) of each ext filesystem, in disk order."""
    for number, (start, _count) in enumerate(partitions(stream), 1):
        block = read_at(stream, start * SECTOR + 1024, 1024)
        if len(block) == 1024 and struct.unpack_from("<H", block, 56)[0] == EXT_MAGIC:
            yield number, struct.unpack_from("<I", block, 96)[0]


def check(path: str) -> Tuple[int, str]:
    """(exit status, message) for the image at PATH."""
    try:
        with gzip.open(path, "rb") as stream:
            found = list(ext_superblocks(stream))
    except (OSError, EOFError, struct.error) as error:
        return 3, f"could not read the partitions: {error}"
    if not found:
        return 3, "no ext filesystem found in the image"
    dirty = [number for number, flags in found if flags & INCOMPAT_RECOVER]
    if dirty:
        listed = ", ".join(f"partition {number}" for number in dirty)
        return 1, f"{listed} was copied while mounted read-write (its journal needs recovery)"
    return 0, "ext filesystems clean: " + ", ".join(f"partition {number}" for number, _ in found)


def main(argv: List[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        return 2
    status, message = check(argv[1])
    print(message)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
