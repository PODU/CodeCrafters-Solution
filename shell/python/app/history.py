class History:
    def __init__(self):
        self.entries: list = []
        # Entries before this index are already on disk, so `history -a` skips them.
        self.saved = 0

    def add(self, line: str):
        self.entries.append(line)

    def clear(self):
        self.entries.clear()
        self.saved = 0

    def format(self, limit: int) -> str:
        """The most recent entries, numbered from 1 over the whole history."""
        start = max(0, len(self.entries) - limit)
        return "".join("%5d  %s\n" % (i + 1, self.entries[i]) for i in range(start, len(self.entries)))

    def read_from(self, path: str):
        with open(path, encoding="utf-8") as f:
            self.entries.extend(line for line in f.read().splitlines() if line.strip())

    def write_to(self, path: str):
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.writelines(entry + "\n" for entry in self.entries)
        self.saved = len(self.entries)

    def append_unsaved_to(self, path: str):
        with open(path, "a", encoding="utf-8", newline="\n") as f:
            f.writelines(entry + "\n" for entry in self.entries[self.saved:])
        self.saved = len(self.entries)

    def load_at_startup(self, path: str):
        """A missing HISTFILE just means starting with no history."""
        try:
            self.read_from(path)
        except OSError:
            pass
        self.saved = len(self.entries)

    def save_at_exit(self, path: str):
        try:
            self.append_unsaved_to(path)
        except OSError:
            pass  # we're on the way out; there's nobody left to tell
