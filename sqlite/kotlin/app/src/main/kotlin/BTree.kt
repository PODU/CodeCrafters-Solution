/**
 * Walks the b-trees that hold tables and indexes.
 *
 * Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
 * cells hold a child page plus the largest rowid in that child. Index entries
 * live in interior cells as well as leaves, so a search has to look at both.
 */
class BTree(private val database: Database) {
    fun interface RowVisitor {
        fun visit(rowid: Long, payload: ByteArray)
    }

    /** Visits every row of a table, in rowid order. */
    fun scanTable(rootPage: Int, visitor: RowVisitor) {
        val page = database.page(rootPage)
        for (i in 0 until page.cellCount) {
            val cell = page.cell(i)
            if (page.isLeaf) {
                val size = cell.varint()
                val rowid = cell.varint()
                visitor.visit(rowid, readPayload(cell, size, tableLeaf = true))
            } else {
                scanTable(cell.u32(), visitor)
            }
        }
        if (!page.isLeaf) {
            scanTable(page.rightMostPointer, visitor)
        }
    }

    /** Counts rows without decoding any of them. */
    fun countRows(rootPage: Int): Long {
        val page = database.page(rootPage)
        if (page.isLeaf) {
            return page.cellCount.toLong()
        }
        var count = countRows(page.rightMostPointer)
        for (i in 0 until page.cellCount) {
            count += countRows(page.cell(i).u32())
        }
        return count
    }

    /** Finds one row by rowid, or returns null if there's no such row. */
    fun findRow(rootPage: Int, rowid: Long): ByteArray? {
        var page = database.page(rootPage)
        while (!page.isLeaf) {
            // The row is under the first cell whose key is at least the rowid,
            // or under the right-most pointer if every key is smaller.
            var child = page.rightMostPointer
            var low = 0
            var high = page.cellCount - 1
            while (low <= high) {
                val middle = (low + high) ushr 1
                val cell = page.cell(middle)
                val leftChild = cell.u32()
                if (cell.varint() >= rowid) {
                    child = leftChild
                    high = middle - 1
                } else {
                    low = middle + 1
                }
            }
            page = database.page(child)
        }

        var low = 0
        var high = page.cellCount - 1
        while (low <= high) {
            val middle = (low + high) ushr 1
            val cell = page.cell(middle)
            val size = cell.varint()
            val key = cell.varint()
            when {
                key == rowid -> return readPayload(cell, size, tableLeaf = true)
                key < rowid -> low = middle + 1
                else -> high = middle - 1
            }
        }
        return null
    }

    /**
     * Hands over the rowid of every index entry whose first column equals key.
     * Entries are sorted, so whole subtrees that are all too small or all too
     * big get skipped without being read.
     */
    fun searchIndex(rootPage: Int, key: Any, rowids: (Long) -> Unit) {
        val page = database.page(rootPage)
        for (i in 0 until page.cellCount) {
            val cell = page.cell(i)
            val leftChild = if (page.isLeaf) 0 else cell.u32()
            val size = cell.varint()
            val entry = Records.decode(readPayload(cell, size, tableLeaf = false), database.textEncoding)
            val comparison = Values.compare(entry[0], key)
            if (comparison < 0) {
                continue // this entry, and everything to its left, is too small
            }
            if (!page.isLeaf) {
                searchIndex(leftChild, key, rowids)
            }
            if (comparison > 0) {
                return // everything from here on is too big
            }
            rowids(entry.last() as Long) // the last column of an index entry is the rowid
        }
        if (!page.isLeaf) {
            searchIndex(page.rightMostPointer, key, rowids)
        }
    }

    /**
     * Reads a cell's payload. A payload too big for its page keeps only its
     * first part here. The rest goes in a chain of overflow pages, each of
     * which starts with the number of the next one.
     */
    private fun readPayload(cell: Cursor, size: Long, tableLeaf: Boolean): ByteArray {
        val usable = database.usableSize
        val maxLocal = if (tableLeaf) usable - 35 else (usable - 12) * 64 / 255 - 23
        if (size <= maxLocal) {
            return cell.take(size.toInt())
        }

        // How much stays on the page comes from this formula in the file format docs.
        val minLocal = (usable - 12) * 32 / 255 - 23
        var local = minLocal + ((size - minLocal) % (usable - 4)).toInt()
        if (local > maxLocal) {
            local = minLocal
        }

        val payload = ByteArray(size.toInt())
        cell.data.copyInto(payload, 0, cell.position, cell.position + local)
        var filled = local
        var overflowPage = Cursor(cell.data, cell.position + local).u32()
        while (filled < size) {
            val overflow = database.page(overflowPage)
            overflowPage = Cursor(overflow.data, 0).u32()
            val chunk = minOf(size - filled, (usable - 4).toLong()).toInt()
            overflow.data.copyInto(payload, filled, 4, 4 + chunk)
            filled += chunk
        }
        return payload
    }
}
