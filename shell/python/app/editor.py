"""A small stand-in for readline: typing, cursor keys, history and TAB completion."""

import os

try:
    import termios
except ImportError:  # not on Linux; the editor still works, just without raw mode
    termios = None

BELL = "\x07"
CLEAR_LINE = "\r\x1b[K"

CTRL_A, CTRL_C, CTRL_D, CTRL_E, BACKSPACE, TAB = 1, 3, 4, 5, 8, 9
NEWLINE, RETURN, CTRL_U, ESCAPE, DELETE = 10, 13, 21, 27, 127


def _write(text: str):
    data = text.encode("utf-8")
    while data:
        data = data[os.write(1, data):]


def _left(columns: int) -> str:
    return f"\x1b[{columns}D" if columns else ""


class Terminal:
    """Raw mode only matters when stdin is a terminal. Otherwise we leave it alone."""

    def __init__(self):
        self.original = None
        if termios is not None and os.isatty(0):
            try:
                self.original = termios.tcgetattr(0)
            except termios.error:
                self.original = None

    def enter_raw_mode(self):
        if self.original is None:
            return
        raw = termios.tcgetattr(0)
        # -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
        raw[3] &= ~(termios.ICANON | termios.ECHO | termios.ISIG)
        raw[6][termios.VMIN] = 1
        raw[6][termios.VTIME] = 0
        termios.tcsetattr(0, termios.TCSANOW, raw)

    def leave_raw_mode(self):
        if self.original is not None:
            termios.tcsetattr(0, termios.TCSANOW, self.original)


class LineEditor:
    def __init__(self, history, completer):
        self.terminal = Terminal()
        self.history = history
        self.completer = completer
        self.line = ""
        self.cursor = 0
        self.prompt = ""

    def read_line(self, prompt: str):
        """The next line, or None at end of input."""
        # Go raw before showing the prompt, so nothing typed straight away gets echoed
        # by the terminal behind our back.
        self.terminal.enter_raw_mode()
        try:
            _write(prompt)
            return self._edit(prompt)
        finally:
            self.terminal.leave_raw_mode()

    def _read_byte(self):
        # One byte at a time, straight from the descriptor: buffering could swallow
        # input meant for the program the user is about to run.
        data = os.read(0, 1)
        return data[0] if data else -1

    def _edit(self, prompt):
        self.prompt = prompt
        self.line = ""
        self.cursor = 0
        position = len(self.history.entries)
        unfinished = ""
        previous_was_tab = False

        while True:
            key = self._read_byte()
            if key == -1:
                return self.line if self.line else None
            if key in (NEWLINE, RETURN):
                _write("\n")
                return self.line
            if key == TAB:
                self._complete(previous_was_tab)
            elif key in (BACKSPACE, DELETE):
                self._delete_before_cursor()
            elif key == ESCAPE:
                if self._read_byte() == ord("["):
                    code = self._read_byte()
                    if code == ord("A") and position > 0:
                        if position == len(self.history.entries):
                            unfinished = self.line
                        position -= 1
                        self._replace_line(self.history.entries[position])
                    elif code == ord("B") and position < len(self.history.entries):
                        position += 1
                        entries = self.history.entries
                        self._replace_line(unfinished if position == len(entries) else entries[position])
                    elif code == ord("C"):
                        self._move_cursor(min(self.cursor + 1, len(self.line)))
                    elif code == ord("D"):
                        self._move_cursor(max(self.cursor - 1, 0))
                    elif code == ord("H"):
                        self._move_cursor(0)
                    elif code == ord("F"):
                        self._move_cursor(len(self.line))
                    elif code == ord("3"):
                        self._read_byte()  # the ~ that ends the Delete key's sequence
                        self._delete_at_cursor()
            elif key == CTRL_A:
                self._move_cursor(0)
            elif key == CTRL_E:
                self._move_cursor(len(self.line))
            elif key == CTRL_U:
                self.line = self.line[self.cursor:]
                self.cursor = 0
                self._redraw()
            elif key == CTRL_C:
                _write("^C\n" + prompt)
                self.line = ""
                self.cursor = 0
                position = len(self.history.entries)
                unfinished = ""
            elif key == CTRL_D:
                if not self.line:
                    _write("\n")
                    return None
                self._delete_at_cursor()
            elif key >= 0x20:
                self._insert(self._read_character(key))
            previous_was_tab = key == TAB

    def _read_character(self, first: int) -> str:
        """Non-ASCII characters arrive as several bytes, and the first says how many."""
        extra = 3 if first >= 0xF0 else 2 if first >= 0xE0 else 1 if first >= 0xC0 else 0
        data = bytes([first]) + b"".join(os.read(0, 1) for _ in range(extra))
        return data.decode("utf-8", "replace")

    def _complete(self, second_tab_in_a_row: bool):
        completion = self.completer.complete(self.line, self.cursor)
        if completion.replacement is not None:
            self.line = self.line[:completion.word_start] + completion.replacement + self.line[self.cursor:]
            self.cursor = completion.word_start + len(completion.replacement)
            self._redraw()
        elif second_tab_in_a_row and completion.choices:
            _write("\n" + "  ".join(completion.choices) + "\n")
            self._redraw()
        else:
            _write(BELL)

    def _insert(self, text: str):
        self.line = self.line[:self.cursor] + text + self.line[self.cursor:]
        self.cursor += len(text)
        rest = self.line[self.cursor:]
        _write(text + rest + _left(len(rest)))

    def _delete_before_cursor(self):
        if self.cursor > 0:
            self.line = self.line[:self.cursor - 1] + self.line[self.cursor:]
            self.cursor -= 1
            rest = self.line[self.cursor:]
            _write("\b" + rest + " " + _left(len(rest) + 1))

    def _delete_at_cursor(self):
        if self.cursor < len(self.line):
            self.line = self.line[:self.cursor] + self.line[self.cursor + 1:]
            rest = self.line[self.cursor:]
            _write(rest + " " + _left(len(rest) + 1))

    def _move_cursor(self, position: int):
        if position < self.cursor:
            _write(_left(self.cursor - position))
        elif position > self.cursor:
            _write(f"\x1b[{position - self.cursor}C")
        self.cursor = position

    def _replace_line(self, text: str):
        self.line = text
        self.cursor = len(text)
        self._redraw()

    def _redraw(self):
        _write(CLEAR_LINE + self.prompt + self.line + _left(len(self.line) - self.cursor))
