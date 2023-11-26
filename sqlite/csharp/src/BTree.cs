/// <summary>
/// Walks the b-trees that hold tables and indexes.
///
/// Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
/// cells hold a child page plus the largest rowid in that child. Index entries
/// live in interior cells as well as leaves, so a search has to look at both.
/// </summary>
internal sealed class BTree
{
    public delegate void RowVisitor(long rowid, byte[] payload);

    private readonly Database database;

    public BTree(Database database)
    {
        this.database = database;
    }

    /// <summary>Visits every row of a table, in rowid order.</summary>
    public void ScanTable(int rootPage, RowVisitor visitor)
    {
        Page page = database.Page(rootPage);
        for (int i = 0; i < page.CellCount; i++)
        {
            Cursor cell = page.Cell(i);
            if (page.IsLeaf)
            {
                long size = cell.Varint();
                long rowid = cell.Varint();
                visitor(rowid, ReadPayload(cell, size, true));
            }
            else
            {
                ScanTable(cell.U32(), visitor);
            }
        }
        if (!page.IsLeaf)
        {
            ScanTable(page.RightMostPointer, visitor);
        }
    }

    /// <summary>Counts rows without decoding any of them.</summary>
    public long CountRows(int rootPage)
    {
        Page page = database.Page(rootPage);
        if (page.IsLeaf)
        {
            return page.CellCount;
        }
        long count = CountRows(page.RightMostPointer);
        for (int i = 0; i < page.CellCount; i++)
        {
            count += CountRows(page.Cell(i).U32());
        }
        return count;
    }

    /// <summary>Finds one row by rowid, or returns null if there's no such row.</summary>
    public byte[]? FindRow(int rootPage, long rowid)
    {
        Page page = database.Page(rootPage);
        while (!page.IsLeaf)
        {
            // The row is under the first cell whose key is at least the rowid,
            // or under the right-most pointer if every key is smaller.
            int child = page.RightMostPointer;
            int low = 0;
            int high = page.CellCount - 1;
            while (low <= high)
            {
                int middle = (low + high) >>> 1;
                Cursor cell = page.Cell(middle);
                int leftChild = cell.U32();
                if (cell.Varint() >= rowid)
                {
                    child = leftChild;
                    high = middle - 1;
                }
                else
                {
                    low = middle + 1;
                }
            }
            page = database.Page(child);
        }

        int lo = 0;
        int hi = page.CellCount - 1;
        while (lo <= hi)
        {
            int middle = (lo + hi) >>> 1;
            Cursor cell = page.Cell(middle);
            long size = cell.Varint();
            long key = cell.Varint();
            if (key == rowid)
            {
                return ReadPayload(cell, size, true);
            }
            if (key < rowid)
            {
                lo = middle + 1;
            }
            else
            {
                hi = middle - 1;
            }
        }
        return null;
    }

    /// <summary>
    /// Hands over the rowid of every index entry whose first column equals key.
    /// Entries are sorted, so whole subtrees that are all too small or all too
    /// big get skipped without being read. The first column is sorted by its
    /// collation, and backwards if it's DESC.
    /// </summary>
    public void SearchIndex(int rootPage, object key, string collation, bool descending, Action<long> rowids)
    {
        Page page = database.Page(rootPage);
        for (int i = 0; i < page.CellCount; i++)
        {
            Cursor cell = page.Cell(i);
            int leftChild = page.IsLeaf ? 0 : cell.U32();
            long size = cell.Varint();
            List<object?> entry = Records.Decode(ReadPayload(cell, size, false), database.TextEncoding);
            int comparison = Values.Compare(entry[0], key, collation);
            if (descending)
            {
                comparison = -comparison; // "too small" now means comes too early
            }
            if (comparison < 0)
            {
                continue; // this entry, and everything to its left, is too small
            }
            if (!page.IsLeaf)
            {
                SearchIndex(leftChild, key, collation, descending, rowids);
            }
            if (comparison > 0)
            {
                return; // everything from here on is too big
            }
            rowids((long)entry[^1]!); // the last column of an index entry is the rowid
        }
        if (!page.IsLeaf)
        {
            SearchIndex(page.RightMostPointer, key, collation, descending, rowids);
        }
    }

    /// <summary>
    /// Reads a cell's payload. A payload too big for its page keeps only its
    /// first part here. The rest goes in a chain of overflow pages, each of
    /// which starts with the number of the next one.
    /// </summary>
    private byte[] ReadPayload(Cursor cell, long size, bool tableLeaf)
    {
        int usable = database.UsableSize;
        int maxLocal = tableLeaf ? usable - 35 : (usable - 12) * 64 / 255 - 23;
        if (size <= maxLocal)
        {
            return cell.Take((int)size);
        }

        // How much stays on the page comes from this formula in the file format docs.
        int minLocal = (usable - 12) * 32 / 255 - 23;
        int local = minLocal + (int)((size - minLocal) % (usable - 4));
        if (local > maxLocal)
        {
            local = minLocal;
        }

        byte[] payload = new byte[(int)size];
        Array.Copy(cell.Data, cell.Position, payload, 0, local);
        int filled = local;
        int overflowPage = new Cursor(cell.Data, cell.Position + local).U32();
        while (filled < size)
        {
            Page overflow = database.Page(overflowPage);
            overflowPage = new Cursor(overflow.Data, 0).U32();
            int chunk = (int)Math.Min(size - filled, usable - 4);
            Array.Copy(overflow.Data, 4, payload, filled, chunk);
            filled += chunk;
        }
        return payload;
    }
}
