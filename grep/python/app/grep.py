"""Runs a compiled pattern over stdin or files and prints what grep would."""

import os
import sys

HIGHLIGHT_START = "\033[01;31m"
HIGHLIGHT_END = "\033[m"


def _decode(data):
    # surrogateescape keeps bytes that aren't valid UTF-8, so they come back out unchanged.
    return data.decode("utf-8", "surrogateescape")


def split_lines(content):
    """Lines split on \\n. A newline at the very end finishes the last line rather than
    starting a new one. Completely empty input still counts as one empty line."""
    lines = content.split("\n")
    if len(lines) > 1 and lines[-1] == "":
        lines.pop()
    return lines


class Grep:
    def __init__(self, regex, only_matching=False, recursive=False, color="never"):
        self.regex = regex
        self.only_matching = only_matching
        self.recursive = recursive
        self.highlight = color == "always" or (color == "auto" and sys.stdout.isatty())
        self.out = []
        self.any_matched = False
        self.any_errors = False

    def run(self, files):
        """Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 on errors."""
        if not files and self.recursive:
            self._walk(".", "")
        elif not files:
            self._search(_decode(sys.stdin.buffer.read()), None)
        else:
            show_names = len(files) > 1
            for name in files:
                if os.path.isdir(name):
                    if self.recursive:
                        root = name.rstrip("/") or "/"
                        self._walk(name, root if root.endswith("/") else root + "/")
                    else:
                        self._error(f"{name}: Is a directory")
                else:
                    self._search_file(name, name, show_names)
        self._flush()
        if self.any_errors:
            return 2
        return 0 if self.any_matched else 1

    def _walk(self, directory, prefix):
        """Depth first, in name order. With -r every match gets its file's path in front."""
        try:
            entries = sorted(os.listdir(directory))
        except OSError as e:
            self._error(f"{prefix or directory}: {e.strerror}")
            return
        for entry in entries:
            path = os.path.join(directory, entry)
            name = prefix + entry
            if os.path.isdir(path):
                self._walk(path, name + "/")
            elif os.path.isfile(path):
                self._search_file(path, name, True)

    def _search_file(self, path, name, show_name):
        try:
            with open(path, "rb") as f:
                content = _decode(f.read())
        except FileNotFoundError:
            self._error(f"{name}: No such file or directory")
            return
        except OSError as e:
            self._error(f"{name}: {e.strerror}")
            return
        self._search(content, name if show_name else None)

    def _search(self, content, file_name):
        prefix = "" if file_name is None else file_name + ":"
        for line in split_lines(content):
            if self.regex.find(line) is None:
                continue
            self.any_matched = True
            if self.only_matching:
                for start, end in self._matches_in(line):
                    self.out.append(prefix + self._paint(line[start:end]) + "\n")
            elif self.highlight:
                self.out.append(prefix + self._highlight_matches(line) + "\n")
            else:
                self.out.append(prefix + line + "\n")

    def _matches_in(self, line):
        """Every non-overlapping match in the line, left to right. Empty matches are
        skipped, since there's nothing in them to print or colour."""
        start = 0
        while start <= len(line):
            match = self.regex.find(line, start)
            if match is None:
                return
            if match[0] == match[1]:
                start = match[0] + 1
            else:
                yield match
                start = match[1]

    def _highlight_matches(self, line):
        pieces, written = [], 0
        for start, end in self._matches_in(line):
            pieces.append(line[written:start])
            pieces.append(self._paint(line[start:end]))
            written = end
        pieces.append(line[written:])
        return "".join(pieces)

    def _paint(self, text):
        return HIGHLIGHT_START + text + HIGHLIGHT_END if self.highlight else text

    def _flush(self):
        if self.out:
            sys.stdout.buffer.write("".join(self.out).encode("utf-8", "surrogateescape"))
            self.out.clear()
        sys.stdout.buffer.flush()

    def _error(self, message):
        self._flush()
        print(f"grep: {message}", file=sys.stderr)
        self.any_errors = True
