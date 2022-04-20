"""Members ordered by score, with ties broken by name."""

from bisect import bisect_left, insort
from typing import Optional


class SortedSet:
    def __init__(self):
        # Two views of the same members: one to look up a score, one to keep the order.
        self._scores: dict = {}
        self._ordered: list = []  # sorted (score, name) pairs

    def add(self, name: str, score: float) -> bool:
        """True when the member is new, False when only its score changed."""
        previous = self._scores.get(name)
        self._scores[name] = score
        if previous is not None:
            self._discard(previous, name)
        insort(self._ordered, (score, name))
        return previous is None

    def remove(self, name: str) -> bool:
        score = self._scores.pop(name, None)
        if score is None:
            return False
        self._discard(score, name)
        return True

    def score(self, name: str) -> Optional[float]:
        return self._scores.get(name)

    def rank(self, name: str) -> Optional[int]:
        """Zero-based position, or None when the member isn't here."""
        score = self._scores.get(name)
        return None if score is None else bisect_left(self._ordered, (score, name))

    def __len__(self) -> int:
        return len(self._scores)

    def range(self, start: int, stop: int) -> list:
        """Names from position start to stop, both included."""
        return [name for _, name in self._ordered[start:stop + 1]]

    def scores(self) -> dict:
        return self._scores

    def _discard(self, score: float, name: str) -> None:
        index = bisect_left(self._ordered, (score, name))
        if index < len(self._ordered) and self._ordered[index] == (score, name):
            del self._ordered[index]
