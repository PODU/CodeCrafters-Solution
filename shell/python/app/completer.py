"""Decides what pressing TAB should do. Showing the result is the line editor's job."""

import os
import subprocess
from dataclasses import dataclass, field

from app.builtins import NAMES, executables_starting_with

CHARS_TO_ESCAPE = " \t'\"\\$&|<>;()*?#`!"


@dataclass
class Completion:
    """replacement is the new text for line[word_start:cursor], or None. Then choices
    holds what the user could pick from, and it's empty when nothing matched."""
    word_start: int
    replacement: str = None
    choices: list = field(default_factory=list)


class _WordUnderCursor:
    """Works out which word the cursor is on, reading quotes and escapes on the way."""

    def __init__(self, before_cursor: str):
        self.earlier = []
        self.start = 0
        self.after_redirection = False
        current = []
        quote = None
        i = 0
        while i < len(before_cursor):
            c = before_cursor[i]
            has_next = i + 1 < len(before_cursor)
            if quote == "'":
                if c == "'":
                    quote = None
                else:
                    current.append(c)
            elif quote == '"':
                if c == '"':
                    quote = None
                elif c == "\\" and has_next and before_cursor[i + 1] in '"\\$`':
                    i += 1
                    current.append(before_cursor[i])
                else:
                    current.append(c)
            elif c in "'\"":
                quote = c
            elif c == "\\" and has_next:
                i += 1
                current.append(before_cursor[i])
            elif c.isspace():
                self._finish_word(current, i + 1)
            elif c in "|&":
                self._finish_word(current, i + 1)
                self.earlier = []  # a new command starts here
                self.after_redirection = False
            elif c == ">":
                self._finish_word(current, i + 1)
                self.after_redirection = True
            else:
                current.append(c)
            i += 1
        self.text = "".join(current)

    def _finish_word(self, current, next_start):
        if current:
            if not self.after_redirection:
                self.earlier.append("".join(current))
            self.after_redirection = False
            current.clear()
        self.start = next_start

    def in_command_position(self):
        return not self.earlier and not self.after_redirection

    def command(self):
        return self.earlier[0] if self.earlier else ""

    def previous(self):
        return self.earlier[-1] if self.earlier else ""


class Completer:
    def __init__(self, shell):
        self.shell = shell

    def complete(self, line: str, cursor: int) -> Completion:
        word = _WordUnderCursor(line[:cursor])
        if word.in_command_position() and "/" not in word.text:
            names = executables_starting_with(word.text) | {b for b in NAMES if b.startswith(word.text)}
            return _choose(word, "", {name: False for name in names}, escape=True)
        script = None if word.after_redirection else self.shell.completion_scripts.get(word.command())
        if script is not None and not word.in_command_position():
            candidates = {c: False for c in self._run_script(script, word, line, cursor) if c.strip()}
            # Scripts answer with exact text, so it goes in as is.
            return _choose(word, "", candidates, escape=False)
        return self._complete_filename(word)

    def _complete_filename(self, word):
        slash = word.text.rfind("/")
        directory_part = word.text[:slash + 1]
        prefix = word.text[slash + 1:]
        home = self.shell.variable("HOME")
        if directory_part.startswith("~/") and home is not None:
            directory = os.path.join(home, directory_part[2:])
        else:
            directory = self.shell.resolve(directory_part or ".")
        candidates = {}
        try:
            for entry in os.scandir(directory):
                if entry.name.startswith(prefix):
                    candidates[entry.name] = entry.is_dir()
        except OSError:
            pass
        return _choose(word, directory_part, candidates, escape=True)

    def _run_script(self, script, word, line, cursor):
        # bash's calling convention: the command, the word being completed and the word
        # before it. For `git <TAB>` the word before it is `git` itself.
        env = dict(os.environ)
        env["COMP_LINE"] = line
        env["COMP_POINT"] = str(len(line[:cursor].encode("utf-8")))
        try:
            result = subprocess.run([script, word.command(), word.text, word.previous()],
                                    cwd=self.shell.cwd, env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        except OSError:
            return []  # a broken script is the same as having no suggestions
        return result.stdout.decode("utf-8", "replace").splitlines()


def _choose(word, directory_part, candidates: dict, escape: bool) -> Completion:
    """One match is completed in full, several are completed as far as they agree, and
    otherwise the user has a choice to make. candidates maps name -> is a directory."""
    if not candidates:
        return Completion(word.start)
    names = sorted(candidates)
    if len(names) == 1:
        name = names[0]
        ending = "/" if candidates[name] else " "
        return Completion(word.start, _render(directory_part + name, escape) + ending)

    typed = word.text[len(directory_part):]
    common = os.path.commonprefix([names[0], names[-1]])
    if len(common) > len(typed) and common.startswith(typed):
        return Completion(word.start, _render(directory_part + common, escape))
    return Completion(word.start, None, [name + "/" if candidates[name] else name for name in names])


def _render(text: str, escape: bool) -> str:
    if not escape:
        return text
    return "".join("\\" + c if c in CHARS_TO_ESCAPE else c for c in text)
