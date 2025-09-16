/**
 * One b-tree page. The page header comes first, then an array of 2-byte
 * pointers to the cells, which live at the far end of the page.
 * Page 1 is special: the 100-byte file header sits in front of its page header.
 */
class Page(val number: Int, val data: ByteArray) {
    private val header = if (number == 1) 100 else 0

    val type: Int
        get() = data[header].toInt() and 0xFF

    val isLeaf: Boolean
        get() = type == LEAF_TABLE || type == LEAF_INDEX

    val cellCount: Int
        get() = Cursor(data, header + 3).u16()

    /** Interior pages point at one more child than they have cells: the right-most one. */
    val rightMostPointer: Int
        get() = Cursor(data, header + 8).u32()

    /** Where cell i starts, counted from the start of the page (even on page 1). */
    fun cellOffset(i: Int): Int {
        val headerSize = if (isLeaf) 8 else 12
        return Cursor(data, header + headerSize + 2 * i).u16()
    }

    fun cell(i: Int): Cursor = Cursor(data, cellOffset(i))

    companion object {
        const val INTERIOR_INDEX = 0x02
        const val INTERIOR_TABLE = 0x05
        const val LEAF_INDEX = 0x0A
        const val LEAF_TABLE = 0x0D
    }
}
