"""Sorted set commands."""

import math

from . import resp
from .errors import CommandError, WrongArgumentCount
from .list_commands import resolve_range
from .parsing import format_number, parse_double, parse_long
from .sorted_set import SortedSet


class SortedSetCommands:
    def __init__(self, db):
        self._db = db

    def register(self, handlers: dict) -> None:
        handlers["ZADD"] = self._add
        handlers["ZRANK"] = self._rank
        handlers["ZRANGE"] = self._range
        handlers["ZCARD"] = self._card
        handlers["ZSCORE"] = self._score
        handlers["ZREM"] = self._remove

    def _set(self, key: str):
        return self._db.get(key, SortedSet)

    def _add(self, client, args):
        key = args[1]
        pairs = args[2:]
        if not pairs or len(pairs) % 2 != 0:
            raise WrongArgumentCount()

        # Parse every score first so a bad one leaves the set untouched.
        scores = [parse_score(pairs[i]) for i in range(0, len(pairs), 2)]

        zset = self._set(key)
        if zset is None:
            zset = SortedSet()
            self._db.put(key, zset)
        added = sum(1 for i, score in enumerate(scores) if zset.add(pairs[i * 2 + 1], score))
        self._db.touch(key)
        return resp.integer(added)

    def _rank(self, client, args):
        zset = self._set(args[1])
        rank = None if zset is None else zset.rank(args[2])
        return resp.NULL_BULK if rank is None else resp.integer(rank)

    def _range(self, client, args):
        zset = self._set(args[1])
        if zset is None:
            return resp.EMPTY_ARRAY
        bounds = resolve_range(parse_long(args[2]), parse_long(args[3]), len(zset))
        return resp.EMPTY_ARRAY if bounds is None else resp.bulk_array(zset.range(*bounds))

    def _card(self, client, args):
        zset = self._set(args[1])
        return resp.integer(0 if zset is None else len(zset))

    def _score(self, client, args):
        zset = self._set(args[1])
        score = None if zset is None else zset.score(args[2])
        return resp.bulk(None if score is None else format_number(score))

    def _remove(self, client, args):
        key = args[1]
        zset = self._set(key)
        if zset is None:
            return resp.integer(0)
        removed = sum(1 for member in args[2:] if zset.remove(member))
        if len(zset) == 0:
            self._db.remove(key)
        elif removed > 0:
            self._db.touch(key)
        return resp.integer(removed)


def parse_score(text: str) -> float:
    lowered = text.lower()
    if lowered in ("inf", "+inf"):
        return math.inf
    if lowered == "-inf":
        return -math.inf
    try:
        score = parse_double(text)
        if not math.isnan(score):
            return score
    except ValueError:
        pass
    raise CommandError("ERR value is not a valid float")
