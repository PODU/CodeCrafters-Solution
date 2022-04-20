"""Streams: XADD, XRANGE and (blocking) XREAD."""

from typing import Optional

from . import resp
from .database import now_millis
from .errors import CommandError, NotAnInteger, WrongArgumentCount
from .parsing import LONG_MAX, parse_long
from .stream import MAX, ZERO, Entry, Stream, format_id


class StreamCommands:
    def __init__(self, db):
        self._db = db

    def register(self, handlers: dict) -> None:
        handlers["XADD"] = self._add
        handlers["XRANGE"] = self._range
        handlers["XREAD"] = self._read

    def _add(self, client, args):
        key = args[1]
        requested = args[2]
        fields = args[3:]
        if not fields or len(fields) % 2 != 0:
            raise WrongArgumentCount()

        stream = self._db.get(key, Stream)
        # Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
        entry_id = next_id(requested, ZERO if stream is None else stream.last_id)
        if stream is None:
            stream = Stream()
            self._db.put(key, stream)
        stream.entries.append(Entry(entry_id, list(fields)))
        stream.last_id = entry_id
        self._db.touch(key)
        return resp.bulk(format_id(entry_id))

    def _range(self, client, args):
        stream = self._db.get(args[1], Stream)
        start = parse_bound(args[2], is_end=False)
        end = parse_bound(args[3], is_end=True)
        if stream is None:
            return resp.EMPTY_ARRAY
        return resp.array(encode(entry) for entry in stream.entries if start <= entry.id <= end)

    def _read(self, client, args):
        """XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ..."""
        block_millis: Optional[int] = None
        streams_at = -1
        i = 1
        while i < len(args) and streams_at < 0:
            option = args[i].upper()
            if option == "BLOCK":
                i += 1
                block_millis = parse_long(args[i])
            elif option == "COUNT":
                i += 1  # accepted, but we always return everything
            elif option == "STREAMS":
                streams_at = i
            else:
                raise CommandError("ERR syntax error")
            i += 1
        remaining = len(args) - streams_at - 1
        if streams_at < 0 or remaining == 0 or remaining % 2 != 0:
            raise CommandError(
                "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.")

        count = remaining // 2
        keys = args[streams_at + 1:streams_at + 1 + count]
        after = []
        for i in range(count):
            text = args[streams_at + 1 + count + i]
            # $ means "only what arrives from now on", so pin it to today's last ID.
            if text == "$":
                stream = self._db.get(keys[i], Stream)
                after.append(ZERO if stream is None else stream.last_id)
            else:
                after.append(parse_bound(text, is_end=False))

        forever = block_millis is None or block_millis == 0
        deadline = None if forever else now_millis() + block_millis
        while True:
            found = self._new_entries(keys, after)
            if found:
                return resp.array(found)
            if block_millis is None:
                return resp.NULL_ARRAY
            if deadline is None:
                self._db.wait(None)
            else:
                wait = deadline - now_millis()
                if wait <= 0:
                    return resp.NULL_ARRAY
                self._db.wait(wait)

    def _new_entries(self, keys: list, after: list) -> list:
        result = []
        for key, last_seen in zip(keys, after):
            stream = self._db.get(key, Stream)
            if stream is None:
                continue
            entries = [encode(entry) for entry in stream.entries if entry.id > last_seen]
            if entries:
                result.append(resp.array([resp.bulk(key), resp.array(entries)]))
        return result


def next_id(requested: str, last: tuple) -> tuple:
    """Handles the three ways to give an ID: 5-3, 5-* and *."""
    if requested == "*":
        millis = max(now_millis(), last[0])
        entry_id = (millis, last[1] + 1 if millis == last[0] else 0)
    else:
        dash = requested.find("-")
        millis = parse_part(requested if dash < 0 else requested[:dash])
        sequence = "0" if dash < 0 else requested[dash + 1:]
        if sequence == "*":
            # Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
            entry_id = (millis, last[1] + 1 if millis == last[0] else (1 if millis == 0 else 0))
        else:
            entry_id = (millis, parse_part(sequence))

    if entry_id == ZERO:
        raise CommandError("ERR The ID specified in XADD must be greater than 0-0")
    if entry_id <= last:
        raise CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item")
    return entry_id


def parse_bound(text: str, is_end: bool) -> tuple:
    """Range ends: - and + for the very start and end, and a bare time means all of its sequences."""
    if text == "-":
        return ZERO
    if text == "+":
        return MAX
    dash = text.find("-")
    if dash < 0:
        return parse_part(text), LONG_MAX if is_end else 0
    return parse_part(text[:dash]), parse_part(text[dash + 1:])


def parse_part(text: str) -> int:
    try:
        value = parse_long(text)
        if value >= 0:
            return value
    except NotAnInteger:
        pass
    raise CommandError("ERR Invalid stream ID specified as stream command argument")


def encode(entry: Entry) -> bytes:
    return resp.array([resp.bulk(format_id(entry.id)), resp.bulk_array(entry.fields)])
