"""Tree objects: a directory listing of names, modes and the hashes of what they point to."""

import os
import stat
from dataclasses import dataclass
from pathlib import Path

from .index import IndexEntry
from .repository import Repository

DIRECTORY = "40000"
FILE = "100644"
EXECUTABLE = "100755"
SYMLINK = "120000"
SUBMODULE = "160000"


@dataclass(frozen=True)
class Entry:
    mode: str
    name: bytes
    sha: str

    @property
    def is_tree(self) -> bool:
        return self.mode == DIRECTORY

    @property
    def type(self) -> str:
        if self.is_tree:
            return "tree"
        return "commit" if self.mode == SUBMODULE else "blob"


def parse(content: bytes) -> list[Entry]:
    """Entries are "<mode> <name>\\0<20 raw hash bytes>", back to back with no separators."""
    entries = []
    position = 0
    while position < len(content):
        space = content.index(b" ", position)
        nul = content.index(b"\0", space)
        mode = content[position:space].decode("ascii")
        name = content[space + 1 : nul]
        sha = content[nul + 1 : nul + 21].hex()
        entries.append(Entry(mode, name, sha))
        position = nul + 21
    return entries


def serialize(entries: list[Entry]) -> bytes:
    # Git sorts by name, but compares a directory as if its name ended in "/".
    # So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
    ordered = sorted(entries, key=lambda e: e.name + b"/" if e.is_tree else e.name)
    return b"".join(e.mode.encode() + b" " + e.name + b"\0" + bytes.fromhex(e.sha) for e in ordered)


def write_tree(repository: Repository, directory: Path) -> str | None:
    """Snapshots a directory as a tree, writing blobs and subtrees as it goes.

    Returns None for a directory with nothing to store: Git can't record empty directories.
    """
    entries = []
    with os.scandir(directory) as listing:
        children = list(listing)
    for child in children:
        if child.name == ".git":
            continue
        name = os.fsencode(child.name)
        if child.is_symlink():
            target = os.fsencode(os.readlink(child.path))
            entries.append(Entry(SYMLINK, name, repository.write("blob", target)))
        elif child.is_dir(follow_symlinks=False):
            subtree = write_tree(repository, Path(child.path))
            if subtree is not None:
                entries.append(Entry(DIRECTORY, name, subtree))
        else:
            mode = EXECUTABLE if _is_executable(child) else FILE
            entries.append(Entry(mode, name, repository.write("blob", Path(child.path).read_bytes())))
    if not entries:
        return None
    return repository.write("tree", serialize(entries))


def _is_executable(entry: os.DirEntry) -> bool:
    # Windows has no execute bit (Python guesses one from the extension), and git ignores it there too.
    return os.name != "nt" and bool(entry.stat(follow_symlinks=False).st_mode & stat.S_IXUSR)


def checkout(repository: Repository, tree_sha: str, directory: Path, prefix: bytes,
             checked_out: list[IndexEntry]) -> None:
    """Recreates a tree's files under a directory, and records each one for the index.
    Used by clone to check out the work tree."""
    directory.mkdir(parents=True, exist_ok=True)
    for entry in parse(repository.read(tree_sha).content):
        target = directory / os.fsdecode(entry.name)
        path = prefix + entry.name
        if entry.mode == DIRECTORY:
            checkout(repository, entry.sha, target, path + b"/", checked_out)
        elif entry.mode == SYMLINK:
            link = repository.read(entry.sha).content
            os.symlink(os.fsdecode(link), target)
            checked_out.append(IndexEntry(path, entry.mode, entry.sha, len(link)))
        elif entry.mode == SUBMODULE:
            target.mkdir(exist_ok=True)  # a submodule: just leave an empty directory
            checked_out.append(IndexEntry(path, entry.mode, entry.sha, 0))
        else:
            content = repository.read(entry.sha).content
            target.write_bytes(content)
            if entry.mode == EXECUTABLE:
                target.chmod(target.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
            checked_out.append(IndexEntry(path, entry.mode, entry.sha, len(content)))
