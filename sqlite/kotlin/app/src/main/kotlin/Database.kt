import java.io.Closeable
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.charset.Charset
import java.nio.file.Path
import java.nio.file.StandardOpenOption

/** A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html */
class Database private constructor(private val file: FileChannel, header: ByteArray) : Closeable {
    /** A row of sqlite_schema: one table, index, view or trigger. */
    data class SchemaEntry(val type: String, val name: String, val tableName: String, val rootPage: Int, val sql: String?)

    val pageSize: Int

    /** The page size minus the bytes some extensions reserve at the end of each page. */
    val usableSize: Int
    val textEncoding: Charset

    // Lookups by rowid keep coming back to the same few interior pages, so keep
    // the most recently used pages around.
    private val cache = object : LinkedHashMap<Int, Page>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Int, Page>): Boolean = size > 256
    }

    init {
        for (i in MAGIC.indices) {
            if (header[i] != MAGIC[i]) {
                throw IOException("file is not a database")
            }
        }
        val size = Cursor(header, 16).u16()
        pageSize = if (size == 1) 65536 else size // 65536 doesn't fit in two bytes, so it's stored as 1
        usableSize = pageSize - (header[20].toInt() and 0xFF)
        textEncoding = when (Cursor(header, 56).u32()) {
            2 -> Charsets.UTF_16LE
            3 -> Charsets.UTF_16BE
            else -> Charsets.UTF_8
        }
    }

    /** Pages are numbered from 1. */
    fun page(number: Int): Page {
        cache[number]?.let { return it }
        val buffer = ByteBuffer.allocate(pageSize)
        val start = (number - 1).toLong() * pageSize
        while (buffer.hasRemaining()) {
            if (file.read(buffer, start + buffer.position()) < 0) {
                throw IOException("page $number is past the end of the file")
            }
        }
        return Page(number, buffer.array()).also { cache[number] = it }
    }

    /** sqlite_schema is an ordinary table whose b-tree is rooted at page 1. */
    fun schema(): List<SchemaEntry> {
        val entries = mutableListOf<SchemaEntry>()
        BTree(this).scanTable(1) { _, payload ->
            val row = Records.decode(payload, textEncoding)
            entries.add(
                SchemaEntry(
                    row[0] as String, row[1] as String, row[2] as String,
                    (row[3] as Long?)?.toInt() ?: 0,
                    row[4] as String?,
                ),
            )
        }
        return entries
    }

    override fun close() {
        file.close()
    }

    companion object {
        private val MAGIC = "SQLite format 3\u0000".toByteArray(Charsets.US_ASCII)

        fun open(path: Path): Database {
            val file = FileChannel.open(path, StandardOpenOption.READ)
            val header = ByteBuffer.allocate(100)
            while (header.hasRemaining() && file.read(header, header.position().toLong()) > 0) {
                // keep reading until the whole header is in
            }
            if (header.hasRemaining()) {
                file.close()
                throw IOException("file is not a database")
            }
            return Database(file, header.array())
        }
    }
}
