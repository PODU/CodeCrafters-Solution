package codecrafters_sqlite

import scala.annotation.tailrec

/**
 * Walks the b-trees that hold tables and indexes.
 *
 * Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
 * cells hold a child page plus the largest rowid in that child. Index entries
 * live in interior cells as well as leaves, so a search has to look at both.
 */
final class BTree(database: Database):
  def scanTable(rootPage: Int, visit: (Long, Array[Byte]) => Unit): Unit =
    val page = database.page(rootPage)
    for i <- 0 until page.cellCount do
      val cell = page.cell(i)
      if page.isLeaf then
        val size = cell.varint()
        val rowid = cell.varint()
        visit(rowid, readPayload(cell, size, tableLeaf = true))
      else scanTable(cell.u32(), visit)
    if !page.isLeaf then scanTable(page.rightMostPointer, visit)

  def countRows(rootPage: Int): Long =
    val page = database.page(rootPage)
    if page.isLeaf then page.cellCount
    else
      countRows(page.rightMostPointer) +
        (0 until page.cellCount).iterator.map(i => countRows(page.cell(i).u32())).sum

  def findRow(rootPage: Int, rowid: Long): Option[Array[Byte]] =
    // The row is under the first cell whose key is at least the rowid,
    // or under the right-most pointer if every key is smaller.
    @tailrec
    def child(page: Page, low: Int, high: Int, found: Int): Int =
      if low > high then found
      else
        val middle = (low + high) >>> 1
        val cell = page.cell(middle)
        val leftChild = cell.u32()
        if cell.varint() >= rowid then child(page, low, middle - 1, leftChild)
        else child(page, middle + 1, high, found)

    @tailrec
    def leaf(page: Page): Page =
      if page.isLeaf then page
      else leaf(database.page(child(page, 0, page.cellCount - 1, page.rightMostPointer)))

    val page = leaf(database.page(rootPage))

    @tailrec
    def search(low: Int, high: Int): Option[Array[Byte]] =
      if low > high then None
      else
        val middle = (low + high) >>> 1
        val cell = page.cell(middle)
        val size = cell.varint()
        val key = cell.varint()
        if key == rowid then Some(readPayload(cell, size, tableLeaf = true))
        else if key < rowid then search(middle + 1, high)
        else search(low, middle - 1)

    search(0, page.cellCount - 1)

  // Calls rowids for every entry whose first column equals key. Entries are
  // sorted, so subtrees that are entirely too small or too big are never read.
  def searchIndex(rootPage: Int, key: Value, rowids: Long => Unit): Unit =
    val page = database.page(rootPage)

    @tailrec
    def visit(i: Int): Unit =
      if i == page.cellCount then
        if !page.isLeaf then searchIndex(page.rightMostPointer, key, rowids)
      else
        val cell = page.cell(i)
        val leftChild = if page.isLeaf then 0 else cell.u32()
        val size = cell.varint()
        val entry = Records.decode(readPayload(cell, size, tableLeaf = false), database.textEncoding)
        val comparison = Values.compare(entry.head, key)
        if comparison < 0 then visit(i + 1) // this entry, and everything to its left, is too small
        else
          if !page.isLeaf then searchIndex(leftChild, key, rowids)
          // If the entry is too big, so is everything from here on.
          if comparison == 0 then
            rowids(entry.last.asInstanceOf[Long]) // the last column of an index entry is the rowid
            visit(i + 1)

    visit(0)

  // A payload too big for its page keeps only its first part here. The rest is
  // in a chain of overflow pages, each starting with the next one's number.
  private def readPayload(cell: Cursor, size: Long, tableLeaf: Boolean): Array[Byte] =
    val usable = database.usableSize
    val maxLocal = if tableLeaf then usable - 35 else (usable - 12) * 64 / 255 - 23
    if size <= maxLocal then cell.take(size.toInt)
    else
      // How much stays on the page comes from this formula in the file format docs.
      val minLocal = (usable - 12) * 32 / 255 - 23
      val surplus = minLocal + ((size - minLocal) % (usable - 4)).toInt
      val local = if surplus > maxLocal then minLocal else surplus

      val payload = new Array[Byte](size.toInt)
      System.arraycopy(cell.data, cell.position, payload, 0, local)
      var filled = local
      var overflowPage = Cursor(cell.data, cell.position + local).u32()
      while filled < size do
        val overflow = database.page(overflowPage)
        overflowPage = Cursor(overflow.data, 0).u32()
        val chunk = math.min(size - filled, (usable - 4).toLong).toInt
        System.arraycopy(overflow.data, 4, payload, filled, chunk)
        filled += chunk
      payload
