package codecrafters_sqlite

import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.charset.{Charset, StandardCharsets}
import java.nio.file.{Path, StandardOpenOption}
import java.util.{LinkedHashMap, Map as JMap}

/** A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html */
final class Database private (file: FileChannel, header: Array[Byte]) extends AutoCloseable:
  import Database.SchemaEntry

  val pageSize: Int =
    val size = Cursor(header, 16).u16()
    if size == 1 then 65536 else size // 65536 doesn't fit in two bytes, so it's stored as 1

  // Minus the bytes some extensions reserve at the end of each page.
  val usableSize: Int = pageSize - (header(20) & 0xff)

  val textEncoding: Charset = Cursor(header, 56).u32() match
    case 2 => StandardCharsets.UTF_16LE
    case 3 => StandardCharsets.UTF_16BE
    case _ => StandardCharsets.UTF_8

  // Lookups by rowid keep coming back to the same few interior pages, so keep
  // the most recently used pages around.
  private val cache = new LinkedHashMap[Int, Page](64, 0.75f, true) {
    override protected def removeEldestEntry(eldest: JMap.Entry[Int, Page]): Boolean = size() > 256
  }

  // Pages are numbered from 1.
  def page(number: Int): Page =
    val cached = cache.get(number)
    if cached != null then cached
    else
      val buffer = ByteBuffer.allocate(pageSize)
      val start = (number - 1).toLong * pageSize
      while buffer.hasRemaining do
        if file.read(buffer, start + buffer.position()) < 0 then
          throw new IOException(s"page $number is past the end of the file")
      val page = Page(number, buffer.array())
      cache.put(number, page)
      page

  // sqlite_schema is an ordinary table rooted at page 1.
  def schema(): List[SchemaEntry] =
    val entries = List.newBuilder[SchemaEntry]
    BTree(this).scanTable(
      1,
      (_, payload) =>
        val row = Records.decode(payload, textEncoding)
        val rootPage = row(3) match
          case page: Long => page.toInt
          case _          => 0 // views and triggers have no b-tree
        entries += SchemaEntry(
          row(0).asInstanceOf[String],
          row(1).asInstanceOf[String],
          row(2).asInstanceOf[String],
          rootPage,
          Option(row(4).asInstanceOf[String])
        )
    )
    entries.result()

  override def close(): Unit = file.close()

object Database:
  // Indexes SQLite creates on its own have no SQL.
  final case class SchemaEntry(kind: String, name: String, tableName: String, rootPage: Int, sql: Option[String])

  private val Magic = "SQLite format 3\u0000".getBytes(StandardCharsets.US_ASCII)

  def open(path: Path): Database =
    val file = FileChannel.open(path, StandardOpenOption.READ)
    val header = ByteBuffer.allocate(100)
    while header.hasRemaining && file.read(header, header.position()) > 0 do ()
    if header.hasRemaining || !header.array().startsWith(Magic) then
      file.close()
      throw new IOException("file is not a database")
    new Database(file, header.array())
