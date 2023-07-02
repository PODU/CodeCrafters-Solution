"""A small backtracking regex engine, written by hand.

It understands literals, ., \\d \\w \\s (and \\D \\W \\S), [classes], ^ and $,
groups with |, the quantifiers * + ? {n} {n,} {n,m}, and backreferences \\1-\\9.

Matching is continuation-passing: every node matches its piece of the text and
then calls ``k(position)`` to match whatever comes after it. If that fails, the
node tries its next option. Greedy quantifiers, alternation and backreferences
all fall out of that one idea.
"""


class PatternError(Exception):
    pass


class _Attempt:
    """One matching attempt: the text, plus where each group's capture starts and ends."""

    __slots__ = ("text", "starts", "ends")

    def __init__(self, text, group_count):
        self.text = text
        self.starts = [-1] * (group_count + 1)
        self.ends = [-1] * (group_count + 1)


# Pattern nodes. Each has match(attempt, pos, k) -> bool.
class _CharTest:
    """Anything that consumes exactly one character."""

    def __init__(self, accepts):
        self.accepts = accepts

    def match(self, a, pos, k):
        return pos < len(a.text) and self.accepts(a.text[pos]) and k(pos + 1)


class _StartOfLine:
    def match(self, a, pos, k):
        return pos == 0 and k(pos)


class _EndOfLine:
    def match(self, a, pos, k):
        return pos == len(a.text) and k(pos)


class _Sequence:
    def __init__(self, parts):
        self.parts = parts

    def match(self, a, pos, k):
        parts = self.parts

        def from_index(i, p):
            if i == len(parts):
                return k(p)
            return parts[i].match(a, p, lambda after: from_index(i + 1, after))

        return from_index(0, pos)


class _Alternation:
    def __init__(self, options):
        self.options = options

    def match(self, a, pos, k):
        return any(option.match(a, pos, k) for option in self.options)


class _Group:
    """A (...) group, which remembers what it matched for backreferences."""

    def __init__(self, number, body):
        self.number = number
        self.body = body

    def match(self, a, pos, k):
        n = self.number
        saved = (a.starts[n], a.ends[n])

        def close(after):
            a.starts[n], a.ends[n] = pos, after
            if k(after):
                return True
            # This path failed, so its capture mustn't leak into the next one tried.
            a.starts[n], a.ends[n] = saved
            return False

        return self.body.match(a, pos, close)


class _Backreference:
    def __init__(self, number):
        self.number = number

    def match(self, a, pos, k):
        start = a.starts[self.number]
        if start < 0:
            return False  # the group hasn't matched anything yet
        captured = a.text[start:a.ends[self.number]]
        return a.text.startswith(captured, pos) and k(pos + len(captured))


class _Repeat:
    """body{lo,hi}, greedy: take as many as possible, then give them back one at a time."""

    def __init__(self, body, lo, hi):
        self.body = body
        self.lo = lo
        self.hi = hi  # None means no upper limit

    def match(self, a, pos, k):
        body, lo, hi = self.body, self.lo, self.hi

        def count_from(count, p):
            if hi is None or count < hi:
                # A repetition that matched nothing would loop forever, so it only
                # counts while we still owe the minimum.
                if body.match(a, p, lambda after: (after != p or count < lo) and count_from(count + 1, after)):
                    return True
            return count >= lo and k(p)

        return count_from(0, pos)


# ASCII only, like grep in the C locale.
def _is_digit(c):
    return "0" <= c <= "9"


def _is_word(c):
    return c == "_" or "0" <= c <= "9" or "a" <= c <= "z" or "A" <= c <= "Z"


def _is_space(c):
    return c == " " or "\t" <= c <= "\r"


_SHORTHANDS = {
    "d": _is_digit,
    "D": lambda c: not _is_digit(c),
    "w": _is_word,
    "W": lambda c: not _is_word(c),
    "s": _is_space,
    "S": lambda c: not _is_space(c),
}


def _literal(ch):
    return lambda c: c == ch


class _Parser:
    def __init__(self, pattern):
        self.pattern = pattern
        self.pos = 0
        self.group_count = 0

    def peek(self):
        return self.pattern[self.pos] if self.pos < len(self.pattern) else ""

    def parse_alternation(self):
        """a|b|c, up to a closing ) or the end of the pattern."""
        options = [self.parse_sequence()]
        while self.peek() == "|":
            self.pos += 1
            options.append(self.parse_sequence())
        return options[0] if len(options) == 1 else _Alternation(options)

    def parse_sequence(self):
        parts = []
        while self.pos < len(self.pattern) and self.peek() not in ("|", ")"):
            parts.append(self.parse_quantifiers(self.parse_atom()))
        return parts[0] if len(parts) == 1 else _Sequence(parts)

    def parse_quantifiers(self, atom):
        while self.pos < len(self.pattern):
            c = self.peek()
            if c == "*":
                atom = _Repeat(atom, 0, None)
            elif c == "+":
                atom = _Repeat(atom, 1, None)
            elif c == "?":
                atom = _Repeat(atom, 0, 1)
            elif c == "{":
                bounds = self.parse_braces()
                if bounds is None:
                    return atom  # not a real quantifier, so the { stays an ordinary character
                atom = _Repeat(atom, *bounds)
                continue
            else:
                return atom
            self.pos += 1
        return atom

    def parse_braces(self):
        """{n}, {n,} or {n,m}. Leaves the position alone and returns None if it's none of those."""
        p, cursor = self.pattern, self.pos + 1

        def digits_at(i):
            j = i
            while j < len(p) and "0" <= p[j] <= "9":
                j += 1
            return j

        end = digits_at(cursor)
        if end == cursor:
            return None
        lo = hi = int(p[cursor:end])
        cursor = end
        if cursor < len(p) and p[cursor] == ",":
            cursor += 1
            end = digits_at(cursor)
            hi = int(p[cursor:end]) if end > cursor else None  # {n,} has no upper limit
            cursor = end
        if cursor >= len(p) or p[cursor] != "}":
            return None
        if hi is not None and hi < lo:
            raise PatternError("Invalid content of \\{\\}")
        self.pos = cursor + 1
        return lo, hi

    def parse_atom(self):
        c = self.pattern[self.pos]
        self.pos += 1
        if c == "(":
            self.group_count += 1
            number = self.group_count  # numbered by where the ( is, so outer groups come first
            body = self.parse_alternation()
            if self.peek() != ")":
                raise PatternError("Unmatched ( or \\(")
            self.pos += 1
            return _Group(number, body)
        if c == "[":
            return self.parse_class()
        if c == ".":
            return _CharTest(lambda ch: ch != "\n")
        if c == "^":
            return _StartOfLine()
        if c == "$":
            return _EndOfLine()
        if c == "\\":
            if self.pos >= len(self.pattern):
                raise PatternError("Trailing backslash")
            escaped = self.pattern[self.pos]
            self.pos += 1
            if "1" <= escaped <= "9":
                return _Backreference(int(escaped))
            return _CharTest(_SHORTHANDS.get(escaped) or _literal(escaped))
        return _CharTest(_literal(c))

    def parse_class(self):
        """[abc], [^abc], [a-z0-9_], and \\d or \\w inside the brackets."""
        p = self.pattern
        negated = self.peek() == "^"
        if negated:
            self.pos += 1
        members = []
        first = True
        while True:
            if self.pos >= len(p):
                raise PatternError("Unmatched [, [^, [:, [., or [=")
            c = p[self.pos]
            self.pos += 1
            if c == "]" and not first:
                break  # a ] straight after [ or [^ is just a character
            first = False
            if c == "\\" and self.pos < len(p):
                escaped = p[self.pos]
                self.pos += 1
                members.append(_SHORTHANDS.get(escaped) or _literal(escaped))
            elif self.peek() == "-" and self.pos + 1 < len(p) and p[self.pos + 1] != "]":
                to = p[self.pos + 1]
                self.pos += 2
                members.append(lambda ch, lo=c, hi=to: lo <= ch <= hi)
            else:
                members.append(_literal(c))

        def in_class(ch):
            return any(member(ch) for member in members) != negated

        return _CharTest(in_class)


class Regex:
    def __init__(self, pattern):
        parser = _Parser(pattern)
        self._root = parser.parse_alternation()
        if parser.pos < len(pattern):
            raise PatternError("Unmatched ) or \\)")
        self._group_count = parser.group_count

    def find(self, text, start=0):
        """The leftmost match at or after start, as (start, end), or None.

        Among matches starting at the same place, the first one the pattern reaches
        wins, so quantifiers are greedy and alternatives are tried left to right.
        """
        for begin in range(start, len(text) + 1):
            end = []
            attempt = _Attempt(text, self._group_count)
            if self._root.match(attempt, begin, lambda pos: end.append(pos) or True):
                return begin, end[0]
        return None
