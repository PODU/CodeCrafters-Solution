from collections import OrderedDict
from dataclasses import dataclass
from typing import BinaryIO

from app import records
from app.btree import BTree
from app.cursor import Cursor
from app.page import Page

_MAGIC = b"SQLite format 3\0"

# Lookups by rowid keep coming back to the same few interior pages, so keep
# the most recently used pages around.
_CACHE_SIZE = 256


@dataclass(frozen=True)
class SchemaEntry:
    """A row of sqlite_schema: one table, index, view or trigger."""

    type: str
    name: str
    table_name: str
    root_page: int
    sql: str | None


class Database:
    """A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html"""

    def __init__(self, path: str) -> None:
        self._file: BinaryIO = open(path, "rb")
        header = self._file.read(100)
        if len(header) < 100 or not header.startswith(_MAGIC):
            self._file.close()
            raise OSError("file is not a database")

        size = Cursor(header, 16).u16()
        self.page_size = 65536 if size == 1 else size  # 65536 doesn't fit in two bytes, so it's stored as 1
        # The page size minus the bytes some extensions reserve at the end of each page.
        self.usable_size = self.page_size - header[20]
        match Cursor(header, 56).u32():
            case 2:
                self.text_encoding = "utf-16-le"
            case 3:
                self.text_encoding = "utf-16-be"
            case _:
                self.text_encoding = "utf-8"
        self._cache: OrderedDict[int, Page] = OrderedDict()

    def page(self, number: int) -> Page:
        """Pages are numbered from 1."""
        cached = self._cache.get(number)
        if cached is not None:
            self._cache.move_to_end(number)
            return cached
        self._file.seek((number - 1) * self.page_size)
        data = self._file.read(self.page_size)
        if len(data) < self.page_size:
            raise OSError(f"page {number} is past the end of the file")
        page = Page(number, data)
        self._cache[number] = page
        if len(self._cache) > _CACHE_SIZE:
            self._cache.popitem(last=False)
        return page

    def schema(self) -> list[SchemaEntry]:
        """sqlite_schema is an ordinary table whose b-tree is rooted at page 1."""
        entries = []
        for _, payload in BTree(self).scan_table(1):
            row = records.decode(payload, self.text_encoding)
            entries.append(SchemaEntry(row[0], row[1], row[2], row[3] or 0, row[4]))
        return entries

    def close(self) -> None:
        self._file.close()

    def __enter__(self) -> "Database":
        return self

    def __exit__(self, *exc_info: object) -> None:
        self.close()
