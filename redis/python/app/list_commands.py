"""Lists, including the blocking BLPOP."""

import math
from collections import deque
from typing import Callable, Optional

from . import resp
from .database import now_millis
from .errors import CommandError, WrongArgumentCount
from .parsing import parse_double, parse_int, parse_long


class ListCommands:
    def __init__(self, db, write_log: Callable[[list], None]):
        self._db = db
        self._write_log = write_log
        # Clients blocked in BLPOP, per key, in the order they started waiting.
        # Whoever has waited longest gets the next element.
        self._waiting: dict = {}

    def register(self, handlers: dict) -> None:
        handlers["RPUSH"] = lambda client, args: self._push(args, at_front=False)
        handlers["LPUSH"] = lambda client, args: self._push(args, at_front=True)
        handlers["LRANGE"] = self._range
        handlers["LLEN"] = self._length
        handlers["LPOP"] = self._pop
        handlers["BLPOP"] = self._blocking_pop

    def _push(self, args, at_front: bool):
        key = args[1]
        values = args[2:]
        if not values:
            raise WrongArgumentCount()

        items = self._list(key)
        if items is None:
            items = []
            self._db.put(key, items)
        if at_front:
            items[0:0] = reversed(values)  # so LPUSH a b c gives c b a, like Redis
        else:
            items.extend(values)
        self._db.touch(key)
        return resp.integer(len(items))

    def _range(self, client, args):
        items = self._list(args[1])
        if items is None:
            return resp.EMPTY_ARRAY
        bounds = resolve_range(parse_long(args[2]), parse_long(args[3]), len(items))
        return resp.EMPTY_ARRAY if bounds is None else resp.bulk_array(items[bounds[0]:bounds[1] + 1])

    def _length(self, client, args):
        items = self._list(args[1])
        return resp.integer(0 if items is None else len(items))

    def _pop(self, client, args):
        key = args[1]
        items = self._list(key)
        if len(args) < 3:
            return resp.bulk(None if items is None else self._remove_first(key, items, 1)[0])

        count = parse_int(args[2])
        if count < 0:
            raise CommandError("ERR value is out of range, must be positive")
        return resp.NULL_ARRAY if items is None else resp.bulk_array(self._remove_first(key, items, count))

    def _blocking_pop(self, client, args):
        keys = args[1:-1]
        if not keys:
            raise WrongArgumentCount()
        try:
            seconds = parse_double(args[-1])
        except ValueError:
            raise CommandError("ERR timeout is not a float or out of range")
        if seconds < 0:
            raise CommandError("ERR timeout is negative")

        ticket = object()
        for key in keys:
            self._waiting.setdefault(key, deque()).append(ticket)
        deadline: Optional[int] = None
        if seconds != 0 and not math.isinf(seconds):
            deadline = now_millis() + math.ceil(seconds * 1000)
        try:
            while True:
                for key in keys:
                    items = self._list(key)
                    if items is not None and self._waiting[key][0] is ticket:
                        value = self._remove_first(key, items, 1)[0]
                        # Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                        self._write_log(["LPOP", key])
                        return resp.bulk_array([key, value])
                if deadline is None:
                    self._db.wait(None)
                else:
                    remaining = deadline - now_millis()
                    if remaining <= 0:
                        return resp.NULL_ARRAY
                    self._db.wait(remaining)
        finally:
            for key in keys:
                queue = self._waiting.get(key)
                if queue is None:
                    continue
                try:
                    queue.remove(ticket)
                except ValueError:
                    pass
                if not queue:
                    del self._waiting[key]
            self._db.notify_all()  # the next client in line may be able to go now

    def _remove_first(self, key: str, items: list, count: int) -> list:
        taken = items[:count]
        del items[:len(taken)]
        if not items:
            self._db.remove(key)  # Redis never keeps an empty list around
        else:
            self._db.touch(key)
        return taken

    def _list(self, key: str) -> Optional[list]:
        return self._db.get(key, list)


def resolve_range(start: int, stop: int, length: int):
    """Redis-style inclusive indexes (negative count from the end) to real ones. None means empty."""
    if start < 0:
        start = max(0, length + start)
    if stop < 0:
        stop = length + stop
    stop = min(stop, length - 1)
    if start >= length or start > stop:
        return None
    return start, stop
