"""The stream value type. IDs are (millis, sequence) tuples, which compare the right way."""

from dataclasses import dataclass, field

ZERO = (0, 0)
MAX = ((1 << 63) - 1, (1 << 63) - 1)


def format_id(entry_id: tuple) -> str:
    return "%d-%d" % entry_id


@dataclass
class Entry:
    id: tuple
    fields: list


@dataclass
class Stream:
    entries: list = field(default_factory=list)
    last_id: tuple = ZERO
