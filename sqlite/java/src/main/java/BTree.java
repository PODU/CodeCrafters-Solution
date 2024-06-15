import java.io.IOException;
import java.util.List;
import java.util.function.LongConsumer;

/**
 * Walks the b-trees that hold tables and indexes.
 *
 * Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
 * cells hold a child page plus the largest rowid in that child. Index entries
 * live in interior cells as well as leaves, so a search has to look at both.
 */
final class BTree {
    interface RowVisitor {
        void visit(long rowid, byte[] payload) throws IOException;
    }

    private final Database database;

    BTree(Database database) {
        this.database = database;
    }

    /** Visits every row of a table, in rowid order. */
    void scanTable(int rootPage, RowVisitor visitor) throws IOException {
        Page page = database.page(rootPage);
        for (int i = 0; i < page.cellCount(); i++) {
            Cursor cell = page.cell(i);
            if (page.isLeaf()) {
                long size = cell.varint();
                long rowid = cell.varint();
                visitor.visit(rowid, readPayload(cell, size, true));
            } else {
                scanTable(cell.u32(), visitor);
            }
        }
        if (!page.isLeaf()) {
            scanTable(page.rightMostPointer(), visitor);
        }
    }

    /** Counts rows without decoding any of them. */
    long countRows(int rootPage) throws IOException {
        Page page = database.page(rootPage);
        if (page.isLeaf()) {
            return page.cellCount();
        }
        long count = countRows(page.rightMostPointer());
        for (int i = 0; i < page.cellCount(); i++) {
            count += countRows(page.cell(i).u32());
        }
        return count;
    }

    /** Finds one row by rowid, or returns null if there's no such row. */
    byte[] findRow(int rootPage, long rowid) throws IOException {
        Page page = database.page(rootPage);
        while (!page.isLeaf()) {
            // The row is under the first cell whose key is at least the rowid,
            // or under the right-most pointer if every key is smaller.
            int child = page.rightMostPointer();
            int low = 0;
            int high = page.cellCount() - 1;
            while (low <= high) {
                int middle = (low + high) >>> 1;
                Cursor cell = page.cell(middle);
                int leftChild = cell.u32();
                if (cell.varint() >= rowid) {
                    child = leftChild;
                    high = middle - 1;
                } else {
                    low = middle + 1;
                }
            }
            page = database.page(child);
        }

        int low = 0;
        int high = page.cellCount() - 1;
        while (low <= high) {
            int middle = (low + high) >>> 1;
            Cursor cell = page.cell(middle);
            long size = cell.varint();
            long key = cell.varint();
            if (key == rowid) {
                return readPayload(cell, size, true);
            } else if (key < rowid) {
                low = middle + 1;
            } else {
                high = middle - 1;
            }
        }
        return null;
    }

    /**
     * Hands over the rowid of every index entry whose first column equals key.
     * Entries are sorted, so whole subtrees that are all too small or all too
     * big get skipped without being read.
     */
    void searchIndex(int rootPage, Object key, LongConsumer rowids) throws IOException {
        Page page = database.page(rootPage);
        for (int i = 0; i < page.cellCount(); i++) {
            Cursor cell = page.cell(i);
            int leftChild = page.isLeaf() ? 0 : cell.u32();
            long size = cell.varint();
            List<Object> entry = Records.decode(readPayload(cell, size, false), database.textEncoding);
            int comparison = Values.compare(entry.get(0), key);
            if (comparison < 0) {
                continue; // this entry, and everything to its left, is too small
            }
            if (!page.isLeaf()) {
                searchIndex(leftChild, key, rowids);
            }
            if (comparison > 0) {
                return; // everything from here on is too big
            }
            rowids.accept((Long) entry.getLast()); // the last column of an index entry is the rowid
        }
        if (!page.isLeaf()) {
            searchIndex(page.rightMostPointer(), key, rowids);
        }
    }

    /**
     * Reads a cell's payload. A payload too big for its page keeps only its
     * first part here. The rest goes in a chain of overflow pages, each of
     * which starts with the number of the next one.
     */
    private byte[] readPayload(Cursor cell, long size, boolean tableLeaf) throws IOException {
        int usable = database.usableSize;
        int maxLocal = tableLeaf ? usable - 35 : (usable - 12) * 64 / 255 - 23;
        if (size <= maxLocal) {
            return cell.take((int) size);
        }

        // How much stays on the page comes from this formula in the file format docs.
        int minLocal = (usable - 12) * 32 / 255 - 23;
        int local = minLocal + (int) ((size - minLocal) % (usable - 4));
        if (local > maxLocal) {
            local = minLocal;
        }

        byte[] payload = new byte[(int) size];
        System.arraycopy(cell.data, cell.position, payload, 0, local);
        int filled = local;
        int overflowPage = new Cursor(cell.data, cell.position + local).u32();
        while (filled < size) {
            Page overflow = database.page(overflowPage);
            overflowPage = new Cursor(overflow.data, 0).u32();
            int chunk = (int) Math.min(size - filled, usable - 4);
            System.arraycopy(overflow.data, 4, payload, filled, chunk);
            filled += chunk;
        }
        return payload;
    }
}
