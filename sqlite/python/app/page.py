from app.cursor import Cursor

INTERIOR_INDEX = 0x02
INTERIOR_TABLE = 0x05
LEAF_INDEX = 0x0A
LEAF_TABLE = 0x0D


class Page:
    """
    One b-tree page. The page header comes first, then an array of 2-byte
    pointers to the cells, which live at the far end of the page.
    Page 1 is special: the 100-byte file header sits in front of its page header.
    """

    def __init__(self, number: int, data: bytes) -> None:
        self.number = number
        self.data = data
        self._header = 100 if number == 1 else 0
        self.type = data[self._header]
        self.is_leaf = self.type in (LEAF_TABLE, LEAF_INDEX)
        self.cell_count = Cursor(data, self._header + 3).u16()

    @property
    def right_most_pointer(self) -> int:
        """Interior pages point at one more child than they have cells: the right-most one."""
        return Cursor(self.data, self._header + 8).u32()

    def cell_offset(self, i: int) -> int:
        """Where cell i starts, counted from the start of the page (even on page 1)."""
        header_size = 8 if self.is_leaf else 12
        return Cursor(self.data, self._header + header_size + 2 * i).u16()

    def cell(self, i: int) -> Cursor:
        return Cursor(self.data, self.cell_offset(i))
