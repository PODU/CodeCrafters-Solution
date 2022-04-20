"""Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET."""

import os
from typing import Optional


class Config:
    def __init__(self, values: dict):
        self._values = values

    @classmethod
    def from_args(cls, args: list) -> "Config":
        values = {
            "port": "6379",
            "dir": os.path.abspath(os.getcwd()),
            "dbfilename": "dump.rdb",
            "appendonly": "no",
            "appenddirname": "appendonlydir",
            "appendfilename": "appendonly.aof",
            "appendfsync": "everysec",
        }
        for i in range(0, len(args) - 1, 2):
            if args[i].startswith("--"):
                values[args[i][2:].lower()] = args[i + 1]
        return cls(values)

    def get(self, name: str) -> Optional[str]:
        """None for settings we've never heard of."""
        return self._values.get(name.lower())

    @property
    def port(self) -> int:
        return int(self._values["port"])

    @property
    def append_only(self) -> bool:
        return self._values["appendonly"].lower() == "yes"

    @property
    def replica_of(self) -> Optional[str]:
        """"host port" when we're a replica, otherwise None."""
        return self._values.get("replicaof")
