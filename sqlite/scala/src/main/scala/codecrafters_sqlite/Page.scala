package codecrafters_sqlite

/**
 * One b-tree page. The page header comes first, then an array of 2-byte
 * pointers to the cells, which live at the far end of the page.
 * Page 1 is special: the 100-byte file header sits in front of its page header.
 */
final class Page(val number: Int, val data: Array[Byte]):
  import Page.*

  private val header = if number == 1 then 100 else 0

  def pageType: Int = data(header) & 0xff

  def isLeaf: Boolean = pageType == LeafTable || pageType == LeafIndex

  def cellCount: Int = Cursor(data, header + 3).u16()

  // Interior pages have one more child than cells: this one.
  def rightMostPointer: Int = Cursor(data, header + 8).u32()

  // Relative to the start of the page, even on page 1.
  def cellOffset(i: Int): Int =
    val headerSize = if isLeaf then 8 else 12
    Cursor(data, header + headerSize + 2 * i).u16()

  def cell(i: Int): Cursor = Cursor(data, cellOffset(i))

object Page:
  val InteriorIndex = 0x02
  val InteriorTable = 0x05
  val LeafIndex = 0x0a
  val LeafTable = 0x0d
