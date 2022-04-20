"""The keyspace.

Like real Redis, only one command runs at a time: callers hold ``db.lock``.
Blocking commands wait on it, and every change notifies it so they can check again.
"""

import threading
import time
from typing import Optional

from .errors import CommandError
from .sorted_set import SortedSet
from .stream import Stream


def now_millis() -> int:
    return time.time_ns() // 1_000_000


class Database:
    def __init__(self):
        self.lock = threading.Condition(threading.RLock())
        self._values: dict = {}
        self._expires_at: dict = {}
        # Bumped on every change to a key. WATCH remembers these, and EXEC compares.
        self._versions: dict = {}

    def get(self, key: str, kind: Optional[type] = None):
        """The value, or None if missing or expired. With kind, complains about other value types."""
        deadline = self._expires_at.get(key)
        if deadline is not None and deadline <= now_millis():
            self._values.pop(key, None)
            del self._expires_at[key]
        value = self._values.get(key)
        if kind is not None and value is not None and not isinstance(value, kind):
            raise CommandError.wrong_type()
        return value

    def put(self, key: str, value) -> None:
        """Stores a value and leaves any expiry alone. SET clears it separately."""
        self._values[key] = value
        self.touch(key)

    def expire_at(self, key: str, deadline: Optional[int]) -> None:
        if deadline is None:
            self._expires_at.pop(key, None)
        else:
            self._expires_at[key] = deadline

    def remove(self, key: str) -> bool:
        existed = self.get(key) is not None
        self._values.pop(key, None)
        self._expires_at.pop(key, None)
        if existed:
            self.touch(key)
        return existed

    def touch(self, key: str) -> None:
        """Call after changing a value in place, like pushing onto a list."""
        self._versions[key] = self._versions.get(key, 0) + 1
        self.lock.notify_all()

    def notify_all(self) -> None:
        self.lock.notify_all()

    def wait(self, timeout_millis: Optional[int]) -> None:
        """Releases the lock until something changes. None means no time limit."""
        self.lock.wait(None if timeout_millis is None else timeout_millis / 1000)

    def version(self, key: str) -> int:
        return self._versions.get(key, 0)

    def keys(self) -> list:
        return [key for key in list(self._values) if self.get(key) is not None]

    def type_of(self, key: str) -> str:
        value = self.get(key)
        if value is None:
            return "none"
        if isinstance(value, str):
            return "string"
        if isinstance(value, list):
            return "list"
        if isinstance(value, SortedSet):
            return "zset"
        return "stream" if isinstance(value, Stream) else "unknown"
