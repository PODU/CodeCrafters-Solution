"""
Walks the b-trees that hold tables and indexes.

Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
cells hold a child page plus the largest rowid in that child. Index entries
live in interior cells as well as leaves, so a search has to look at both.
"""

from collections.abc import Iterator
from typing import TYPE_CHECKING

from app import records, values
from app.cursor import Cursor

if TYPE_CHECKING:
    from app.database import Database


class BTree:
    def __init__(self, database: Database) -> None:
        self.database = database

    def scan_table(self, root_page: int) -> Iterator[tuple[int, bytes]]:
        """Yields (rowid, payload) for every row of a table, in rowid order."""
        page = self.database.page(root_page)
        for i in range(page.cell_count):
            cell = page.cell(i)
            if page.is_leaf:
                size = cell.varint()
                rowid = cell.varint()
                yield rowid, self._read_payload(cell, size, True)
            else:
                yield from self.scan_table(cell.u32())
        if not page.is_leaf:
            yield from self.scan_table(page.right_most_pointer)

    def count_rows(self, root_page: int) -> int:
        """Counts rows without decoding any of them."""
        page = self.database.page(root_page)
        if page.is_leaf:
            return page.cell_count
        count = self.count_rows(page.right_most_pointer)
        for i in range(page.cell_count):
            count += self.count_rows(page.cell(i).u32())
        return count

    def find_row(self, root_page: int, rowid: int) -> bytes | None:
        """Finds one row by rowid, or returns None if there's no such row."""
        page = self.database.page(root_page)
        while not page.is_leaf:
            # The row is under the first cell whose key is at least the rowid,
            # or under the right-most pointer if every key is smaller.
            child = page.right_most_pointer
            low = 0
            high = page.cell_count - 1
            while low <= high:
                middle = (low + high) // 2
                cell = page.cell(middle)
                left_child = cell.u32()
                if cell.varint() >= rowid:
                    child = left_child
                    high = middle - 1
                else:
                    low = middle + 1
            page = self.database.page(child)

        low = 0
        high = page.cell_count - 1
        while low <= high:
            middle = (low + high) // 2
            cell = page.cell(middle)
            size = cell.varint()
            key = cell.varint()
            if key == rowid:
                return self._read_payload(cell, size, True)
            elif key < rowid:
                low = middle + 1
            else:
                high = middle - 1
        return None

    def search_index(self, root_page: int, key: values.Value) -> Iterator[int]:
        """
        Yields the rowid of every index entry whose first column equals key.
        Entries are sorted, so whole subtrees that are all too small or all too
        big get skipped without being read.
        """
        page = self.database.page(root_page)
        for i in range(page.cell_count):
            cell = page.cell(i)
            left_child = 0 if page.is_leaf else cell.u32()
            size = cell.varint()
            entry = records.decode(self._read_payload(cell, size, False), self.database.text_encoding)
            comparison = values.compare(entry[0], key)
            if comparison < 0:
                continue  # this entry, and everything to its left, is too small
            if not page.is_leaf:
                yield from self.search_index(left_child, key)
            if comparison > 0:
                return  # everything from here on is too big
            yield entry[-1]  # the last column of an index entry is the rowid
        if not page.is_leaf:
            yield from self.search_index(page.right_most_pointer, key)

    def _read_payload(self, cell: Cursor, size: int, table_leaf: bool) -> bytes:
        """
        Reads a cell's payload. A payload too big for its page keeps only its
        first part here. The rest goes in a chain of overflow pages, each of
        which starts with the number of the next one.
        """
        usable = self.database.usable_size
        max_local = usable - 35 if table_leaf else (usable - 12) * 64 // 255 - 23
        if size <= max_local:
            return cell.take(size)

        # How much stays on the page comes from this formula in the file format docs.
        min_local = (usable - 12) * 32 // 255 - 23
        local = min_local + (size - min_local) % (usable - 4)
        if local > max_local:
            local = min_local

        payload = bytearray(cell.data[cell.position : cell.position + local])
        overflow_page = Cursor(cell.data, cell.position + local).u32()
        while len(payload) < size:
            overflow = self.database.page(overflow_page)
            overflow_page = Cursor(overflow.data, 0).u32()
            chunk = min(size - len(payload), usable - 4)
            payload += overflow.data[4 : 4 + chunk]
        return bytes(payload)
