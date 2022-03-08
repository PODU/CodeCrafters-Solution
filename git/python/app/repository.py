"""The .git directory and its object database.

Every object is stored as its own zlib-compressed file, named after the SHA-1
of "<type> <size>\\0<content>".
"""

import hashlib
import os
import tempfile
import zlib
from dataclasses import dataclass
from pathlib import Path


class GitError(Exception):
    """A failure that ends the program the way git does: "fatal: ..." and exit 128."""


@dataclass(frozen=True)
class GitObject:
    type: str
    content: bytes


def with_header(type_: str, content: bytes) -> bytes:
    return f"{type_} {len(content)}\0".encode() + content


def hash_object(type_: str, content: bytes) -> str:
    """The hash an object would get, without storing it."""
    return hashlib.sha1(with_header(type_, content)).hexdigest()


class Repository:
    def __init__(self, work_tree: Path):
        self.work_tree = work_tree
        self.git_dir = work_tree / ".git"

    def init(self, branch: str = "main") -> None:
        (self.git_dir / "objects").mkdir(parents=True, exist_ok=True)
        (self.git_dir / "refs" / "heads").mkdir(parents=True, exist_ok=True)
        (self.git_dir / "refs" / "tags").mkdir(parents=True, exist_ok=True)
        (self.git_dir / "HEAD").write_bytes(f"ref: refs/heads/{branch}\n".encode())

    def write(self, type_: str, content: bytes) -> str:
        """Stores an object, if it isn't already there, and returns its hash in hex."""
        stored = with_header(type_, content)
        sha = hashlib.sha1(stored).hexdigest()
        path = self._object_path(sha)
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            # Write somewhere else first and move it into place, so a crash can't leave half an object behind.
            fd, tmp = tempfile.mkstemp(dir=path.parent, prefix="tmp_obj_")
            with os.fdopen(fd, "wb") as f:
                f.write(zlib.compress(stored))
            os.replace(tmp, path)
        return sha

    def read(self, sha: str) -> GitObject:
        path = self._object_path(sha)
        if len(sha) < 3 or not path.is_file():
            raise GitError(f"Not a valid object name {sha}")
        try:
            stored = zlib.decompress(path.read_bytes())
        except zlib.error as e:
            raise GitError(f"object file {path} is corrupt") from e
        header, _, content = stored.partition(b"\0")
        type_, _, _size = header.decode("ascii").partition(" ")
        return GitObject(type_, content)

    def write_ref(self, name: str, sha: str) -> None:
        ref = self.git_dir / name
        ref.parent.mkdir(parents=True, exist_ok=True)
        ref.write_bytes(f"{sha}\n".encode())

    def _object_path(self, sha: str) -> Path:
        # The first two hex digits become a directory, so no one directory ends up with millions of files.
        return self.git_dir / "objects" / sha[:2] / sha[2:]
