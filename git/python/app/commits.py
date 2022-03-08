"""Commit objects are plain text: headers, a blank line, then the message."""

import time

from .repository import GitError, Repository

AUTHOR = "CodeCrafters Python <python@codecrafters.io>"


def commit(repository: Repository, tree: str, parents: list[str], message: str) -> str:
    when = _timestamp()
    lines = [f"tree {tree}"]
    lines += [f"parent {parent}" for parent in parents]
    lines += [f"author {AUTHOR} {when}", f"committer {AUTHOR} {when}", "", message]
    text = "\n".join(lines)
    if not text.endswith("\n"):
        text += "\n"  # git always ends the message with a newline
    return repository.write("commit", text.encode())


def tree_of(repository: Repository, commit_sha: str) -> str:
    """The tree a commit points to, from its first line: "tree <hash>"."""
    obj = repository.read(commit_sha)
    if obj.type != "commit":
        raise GitError(f"{commit_sha} is a {obj.type}, not a commit")
    first_line = obj.content.split(b"\n", 1)[0].decode()
    return first_line.removeprefix("tree ").strip()


def _timestamp() -> str:
    """Seconds since the epoch and the local UTC offset, like "1700000000 +0530"."""
    now = time.time()
    offset_minutes = round(time.localtime(now).tm_gmtoff / 60)
    sign = "-" if offset_minutes < 0 else "+"
    hours, minutes = divmod(abs(offset_minutes), 60)
    return f"{int(now)} {sign}{hours:02d}{minutes:02d}"
