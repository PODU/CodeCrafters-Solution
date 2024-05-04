import hashlib
from dataclasses import dataclass

from app import bencode


@dataclass(frozen=True)
class Torrent:
    """What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link."""

    tracker_url: str | None
    info_hash: bytes
    length: int
    piece_length: int
    piece_hashes: list[bytes]

    @staticmethod
    def from_file(path: str) -> "Torrent":
        with open(path, "rb") as file:
            metainfo = bencode.decode(file.read())
        announce = metainfo[b"announce"].decode("utf-8", "replace")
        info = metainfo[b"info"]
        # The info hash is the SHA-1 of the info dictionary exactly as bencoded.
        return Torrent.from_info(announce, info, sha1(bencode.encode(info)))

    @staticmethod
    def from_info(tracker_url: str | None, info: dict, info_hash: bytes) -> "Torrent":
        """For magnet links, where the info dictionary arrives from a peer instead of a file."""
        pieces = info[b"pieces"]
        hashes = [pieces[i:i + 20] for i in range(0, len(pieces), 20)]
        return Torrent(tracker_url, info_hash, info[b"length"], info[b"piece length"], hashes)

    def size_of_piece(self, index: int) -> int:
        # The last piece is usually shorter.
        return min(self.piece_length, self.length - index * self.piece_length)

    def describe(self) -> str:
        lines = [
            f"Tracker URL: {null_if_none(self.tracker_url)}",
            f"Length: {self.length}",
            f"Info Hash: {self.info_hash.hex()}",
            f"Piece Length: {self.piece_length}",
            "Piece Hashes:",
        ]
        lines += [piece_hash.hex() for piece_hash in self.piece_hashes]
        return "\n".join(lines)


def sha1(data: bytes) -> bytes:
    return hashlib.sha1(data).digest()


def null_if_none(text: str | None) -> str:
    """Prints a missing value the way the Java version does."""
    return "null" if text is None else text
