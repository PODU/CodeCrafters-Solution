"""Plain string keys, plus the commands that work on any key."""

import re

from . import resp
from .database import now_millis
from .errors import CommandError, NotAnInteger, WrongArgumentCount
from .parsing import LONG_MAX, parse_long


class StringCommands:
    def __init__(self, db):
        self._db = db

    def register(self, handlers: dict) -> None:
        handlers["SET"] = self._set
        handlers["GET"] = lambda client, args: resp.bulk(self._db.get(args[1], str))
        handlers["DEL"] = self._del
        handlers["INCR"] = self._incr
        handlers["TYPE"] = lambda client, args: resp.simple(self._db.type_of(args[1]))
        handlers["KEYS"] = self._keys

    def _set(self, client, args):
        key, value = args[1], args[2]
        deadline = None
        i = 3
        while i < len(args):
            option = args[i].upper()
            if option == "EX":
                i += 1
                deadline = now_millis() + parse_long(args[i]) * 1000
            elif option == "PX":
                i += 1
                deadline = now_millis() + parse_long(args[i])
            else:
                raise CommandError("ERR syntax error")
            i += 1
        self._db.put(key, value)
        self._db.expire_at(key, deadline)
        return resp.OK

    def _del(self, client, args):
        if len(args) < 2:
            raise WrongArgumentCount()
        return resp.integer(sum(1 for key in args[1:] if self._db.remove(key)))

    def _incr(self, client, args):
        key = args[1]
        current = self._db.get(key, str)
        try:
            value = (0 if current is None else parse_long(current)) + 1
        except NotAnInteger:
            value = None
        if value is None or value > LONG_MAX:
            raise CommandError("ERR value is not an integer or out of range")
        self._db.put(key, str(value))
        return resp.integer(value)

    def _keys(self, client, args):
        pattern = glob_to_regex(args[1])
        return resp.bulk_array(key for key in self._db.keys() if pattern.fullmatch(key))


def glob_to_regex(glob: str) -> "re.Pattern":
    """Redis patterns: * for anything, ? for one char, [abc] for a set, backslash to escape."""
    regex = []
    i = 0
    while i < len(glob):
        c = glob[i]
        if c == "*":
            regex.append(".*")
        elif c == "?":
            regex.append(".")
        elif c == "[":
            close = glob.find("]", i + 1)
            if close < 0:
                regex.append("\\[")
            else:
                char_set = glob[i + 1:close].replace("\\", "\\\\")
                regex.append("[" + ("\\" + char_set if char_set.startswith("^") else char_set) + "]")
                i = close
        elif c == "\\":
            if i + 1 < len(glob):
                i += 1
                regex.append(re.escape(glob[i]))
        else:
            regex.append(re.escape(c))
        i += 1
    try:
        return re.compile("".join(regex), re.DOTALL)
    except re.error:
        raise CommandError("ERR invalid pattern")
