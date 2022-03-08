"""Writes .git/index, the staging area, after a checkout.

Without it, real git thinks every file was deleted.
Format: https://git-scm.com/docs/index-format (version 2).
"""

import hashlib
import struct
from dataclasses import dataclass

from .repository import Repository


@dataclass(frozen=True)
class IndexEntry:
    path: bytes
    mode: str
    sha: str
    size: int


def write_index(repository: Repository, entries: list[IndexEntry]) -> None:
    out = bytearray(b"DIRC")
    out += struct.pack(">II", 2, len(entries))
    for entry in sorted(entries, key=lambda e: e.path):
        # ctime, mtime, device, inode are left at zero. Git sees the stat data doesn't
        # match, checks the contents instead, and fills it in.
        out += bytes(24)
        out += struct.pack(">IIII", int(entry.mode, 8), 0, 0, entry.size & 0xFFFFFFFF)  # mode, uid, gid, size
        out += bytes.fromhex(entry.sha)
        out += struct.pack(">H", min(len(entry.path), 0xFFF))
        out += entry.path
        # Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
        out += bytes(8 - (62 + len(entry.path)) % 8)
    out += hashlib.sha1(out).digest()  # the file ends with a checksum of everything before it
    (repository.git_dir / "index").write_bytes(bytes(out))
