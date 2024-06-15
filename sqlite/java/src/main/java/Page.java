/**
 * One b-tree page. The page header comes first, then an array of 2-byte
 * pointers to the cells, which live at the far end of the page.
 * Page 1 is special: the 100-byte file header sits in front of its page header.
 */
final class Page {
    static final int INTERIOR_INDEX = 0x02;
    static final int INTERIOR_TABLE = 0x05;
    static final int LEAF_INDEX = 0x0A;
    static final int LEAF_TABLE = 0x0D;

    final int number;
    final byte[] data;
    private final int header;

    Page(int number, byte[] data) {
        this.number = number;
        this.data = data;
        this.header = number == 1 ? 100 : 0;
    }

    int type() {
        return data[header] & 0xFF;
    }

    boolean isLeaf() {
        return type() == LEAF_TABLE || type() == LEAF_INDEX;
    }

    int cellCount() {
        return new Cursor(data, header + 3).u16();
    }

    /** Interior pages point at one more child than they have cells: the right-most one. */
    int rightMostPointer() {
        return new Cursor(data, header + 8).u32();
    }

    /** Where cell i starts, counted from the start of the page (even on page 1). */
    int cellOffset(int i) {
        int headerSize = isLeaf() ? 8 : 12;
        return new Cursor(data, header + headerSize + 2 * i).u16();
    }

    Cursor cell(int i) {
        return new Cursor(data, cellOffset(i));
    }
}
