"""The append-only file.

Every write is stored in the same format clients send it, so it can be replayed
after a restart. A manifest next to it says which file is currently being written.
"""

import os
import re
from typing import Callable

from . import resp
from .resp import RespReader

_WHITESPACE = re.compile(r"[ \t\n\x0b\f\r]+")


class Aof:
    def __init__(self, fd: int, sync_every_write: bool):
        self._fd = fd
        self._sync_every_write = sync_every_write

    @classmethod
    def open(cls, config, replay: Callable[[list], None]) -> "Aof":
        """Sets up the directory, manifest and file if missing, and replays whatever is already there."""
        directory = os.path.join(config.get("dir"), config.get("appenddirname"))
        base_name = config.get("appendfilename")
        manifest = os.path.join(directory, base_name + ".manifest")

        if os.path.exists(manifest):
            file_name = _incremental_file_in(manifest, base_name)
        else:
            os.makedirs(directory, exist_ok=True)
            file_name = base_name + ".1.incr.aof"
            with open(os.path.join(directory, file_name), "wb"):
                pass
            with open(manifest, "wb") as f:
                f.write(resp.to_bytes("file %s seq 1 type i\n" % file_name))

        path = os.path.join(directory, file_name)
        if os.path.exists(path):
            _replay_from(path, replay)
        flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_BINARY", 0)
        fd = os.open(path, flags, 0o644)
        return cls(fd, (config.get("appendfsync") or "").lower() == "always")

    def append(self, command: list) -> None:
        data = resp.bulk_array(command)
        while data:
            written = os.write(self._fd, data)
            data = data[written:]
        if self._sync_every_write:
            # "always" means it must be on disk before the client hears back.
            os.fsync(self._fd)


def _incremental_file_in(manifest: str, base_name: str) -> str:
    """Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i"""
    found = None
    with open(manifest, "rb") as f:
        lines = resp.to_str(f.read()).splitlines()
    for line in lines:
        words = _WHITESPACE.split(line.strip())
        name = kind = None
        for i in range(0, len(words) - 1, 2):
            if words[i] == "file":
                name = words[i + 1]
            elif words[i] == "type":
                kind = words[i + 1]
        if kind == "i" and name is not None:
            found = name  # if there are several, the last one is the newest
    return found if found is not None else base_name + ".1.incr.aof"


def _replay_from(path: str, replay: Callable[[list], None]) -> None:
    with open(path, "rb") as f:
        reader = RespReader(f)
        try:
            while True:
                command = reader.read_command()
                if command is None:
                    return
                if command:
                    replay(command)
        except EOFError:
            # A crash can leave half a command at the end. Everything before it still counts.
            pass
