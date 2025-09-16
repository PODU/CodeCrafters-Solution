import java.nio.charset.Charset

/**
 * The record format, which is how SQLite stores a row: a header listing each
 * column's "serial type", then the column values back to back.
 * https://www.sqlite.org/fileformat.html#record_format
 *
 * Values come back as null, Long, Double, String or ByteArray.
 */
object Records {
    fun decode(payload: ByteArray, textEncoding: Charset): List<Any?> {
        val header = Cursor(payload, 0)
        val headerSize = header.varint().toInt() // this count includes the varint itself
        val serialTypes = mutableListOf<Long>()
        while (header.position < headerSize) {
            serialTypes.add(header.varint())
        }

        val body = Cursor(payload, headerSize)
        return serialTypes.map { readValue(body, it, textEncoding) }
    }

    private fun readValue(body: Cursor, serialType: Long, textEncoding: Charset): Any? =
        when (minOf(serialType, 12L).toInt()) {
            0 -> null
            1 -> body.signed(1)
            2 -> body.signed(2)
            3 -> body.signed(3)
            4 -> body.signed(4)
            5 -> body.signed(6)
            6 -> body.signed(8)
            7 -> Double.fromBits(body.signed(8))
            8 -> 0L // the constants 0 and 1 take no space in the body at all
            9 -> 1L
            10, 11 -> throw IllegalStateException("reserved serial type $serialType")
            // From 12 up: even numbers are blobs, odd numbers are text.
            else -> if (serialType % 2 == 0L) {
                body.take(((serialType - 12) / 2).toInt())
            } else {
                String(body.take(((serialType - 13) / 2).toInt()), textEncoding)
            }
        }
}
