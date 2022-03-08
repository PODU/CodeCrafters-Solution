"""Unpacks a packfile into loose objects.

A pack is "PACK", a version, an object count, then the objects. Each one is either
a whole object, or a delta: a recipe for building it from another object in the pack.
See https://git-scm.com/docs/gitformat-pack
"""

import zlib
from dataclasses import dataclass

from .repository import GitError, GitObject, Repository

TYPE_NAMES = {1: "commit", 2: "tree", 3: "blob", 4: "tag"}
OFS_DELTA = 6  # the base is given as a distance back in the pack
REF_DELTA = 7  # the base is given by its hash


@dataclass
class PendingDelta:
    offset: int
    base_sha: str | None
    base_offset: int
    delta: bytes


class Packfile:
    def __init__(self, pack: bytes):
        self.pack = pack
        self.position = 0

    def unpack_into(self, repository: Repository) -> int:
        """Writes every object in the pack to the repository. Returns how many there were."""
        pack = self.pack
        if len(pack) < 12 or pack[:4] != b"PACK":
            raise GitError("server didn't send a packfile")
        count = int.from_bytes(pack[8:12], "big")
        self.position = 12

        by_offset: dict[int, GitObject] = {}
        by_sha: dict[str, GitObject] = {}
        pending: list[PendingDelta] = []

        for _ in range(count):
            offset = self.position
            type_, size = self._read_header()
            if type_ == OFS_DELTA:
                base_offset = offset - self._read_offset_distance()
                pending.append(PendingDelta(offset, None, base_offset, self._inflate(size)))
            elif type_ == REF_DELTA:
                base_sha = pack[self.position : self.position + 20].hex()
                self.position += 20
                pending.append(PendingDelta(offset, base_sha, -1, self._inflate(size)))
            elif type_ in TYPE_NAMES:
                obj = GitObject(TYPE_NAMES[type_], self._inflate(size))
                by_offset[offset] = obj
                by_sha[repository.write(obj.type, obj.content)] = obj
            else:
                raise GitError(f"unknown object type {type_} in pack")

        # A delta's base may itself be a delta, so keep going until nothing more can be resolved.
        while pending:
            still_waiting = []
            for delta in pending:
                if delta.base_sha is not None:
                    base = by_sha.get(delta.base_sha) or _from_repository(repository, delta.base_sha)
                else:
                    base = by_offset.get(delta.base_offset)
                if base is None:
                    still_waiting.append(delta)
                    continue
                obj = GitObject(base.type, apply_delta(base.content, delta.delta))
                by_offset[delta.offset] = obj
                by_sha[repository.write(obj.type, obj.content)] = obj
            if len(still_waiting) == len(pending):
                raise GitError(f"{len(still_waiting)} delta(s) in the pack have no base object")
            pending = still_waiting
        return count

    def _next_byte(self) -> int:
        if self.position >= len(self.pack):
            raise GitError("pack ended in the middle of an object")
        byte = self.pack[self.position]
        self.position += 1
        return byte

    def _read_header(self) -> tuple[int, int]:
        """The type, and a size varint whose first 4 bits share a byte with the type."""
        byte = self._next_byte()
        type_ = (byte >> 4) & 0x07
        size = byte & 0x0F
        shift = 4
        while byte & 0x80:
            byte = self._next_byte()
            size |= (byte & 0x7F) << shift
            shift += 7
        return type_, size

    def _read_offset_distance(self) -> int:
        """The OFS_DELTA distance has its own varint flavour: each continuation adds
        one before shifting, so that no two encodings mean the same number."""
        byte = self._next_byte()
        distance = byte & 0x7F
        while byte & 0x80:
            byte = self._next_byte()
            distance = ((distance + 1) << 7) | (byte & 0x7F)
        return distance

    def _inflate(self, expected_size: int) -> bytes:
        """Inflates the zlib stream at the current position, and moves past exactly the bytes it used."""
        decompressor = zlib.decompressobj()
        view = memoryview(self.pack)
        chunks = []
        fed = self.position
        try:
            # Feed the stream a slice at a time: zlib stops at the end of the object,
            # and hands back what it didn't need as unused_data.
            while not decompressor.eof:
                if fed >= len(self.pack):
                    raise GitError("pack ended in the middle of an object")
                chunk = view[fed : fed + 65536]
                fed += len(chunk)
                chunks.append(decompressor.decompress(chunk))
        except zlib.error as e:
            raise GitError("corrupt object in pack") from e
        data = b"".join(chunks)
        if len(data) != expected_size:
            raise GitError(f"pack object is {len(data)} bytes, expected {expected_size}")
        self.position = fed - len(decompressor.unused_data)
        return data


def _from_repository(repository: Repository, sha: str) -> GitObject | None:
    try:
        return repository.read(sha)
    except GitError:
        return None


def _read_size(data: bytes, position: int) -> tuple[int, int]:
    """A plain little-endian varint, as used for the two sizes at the start of a delta."""
    value = 0
    shift = 0
    while True:
        byte = data[position]
        position += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            return value, position


def apply_delta(base: bytes, delta: bytes) -> bytes:
    """A delta starts with the base's size and the result's size, then a list of
    instructions: copy a range out of the base, or insert bytes taken from the delta itself."""
    base_size, i = _read_size(delta, 0)
    result_size, i = _read_size(delta, i)
    if base_size != len(base):
        raise GitError(f"delta expects a base of {base_size} bytes, got {len(base)}")

    result = bytearray()
    while i < len(delta):
        instruction = delta[i]
        i += 1
        if instruction & 0x80:
            # Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
            offset = 0
            size = 0
            for bit in range(4):
                if instruction & (1 << bit):
                    offset |= delta[i] << (8 * bit)
                    i += 1
            for bit in range(3):
                if instruction & (1 << (4 + bit)):
                    size |= delta[i] << (8 * bit)
                    i += 1
            if size == 0:
                size = 0x10000  # zero means 64 KiB, the one size that doesn't fit in the bits
            result += base[offset : offset + size]
        elif instruction:
            # Insert the next `instruction` bytes of the delta as they are.
            result += delta[i : i + instruction]
            i += instruction
        else:
            raise GitError("delta contains a reserved zero instruction")
    if len(result) != result_size:
        raise GitError(f"delta produced {len(result)} bytes, expected {result_size}")
    return bytes(result)
