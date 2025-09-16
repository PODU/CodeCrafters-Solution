/** Reads big-endian numbers and SQLite varints out of a byte array, moving forward as it goes. */
class Cursor(val data: ByteArray, var position: Int) {
    fun u8(): Int = data[position++].toInt() and 0xFF

    fun u16(): Int = (u8() shl 8) or u8()

    fun u32(): Int = (u16() shl 16) or u16()

    /** A signed big-endian integer of 1 to 8 bytes, as used in records. */
    fun signed(bytes: Int): Long {
        var value = data[position++].toLong() // the first byte keeps its sign
        repeat(bytes - 1) {
            value = (value shl 8) or u8().toLong()
        }
        return value
    }

    /**
     * A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
     * uses its high bit to say "more follows". A ninth byte, if there is one,
     * gives all 8 of its bits.
     */
    fun varint(): Long {
        var value = 0L
        repeat(8) {
            val b = u8()
            value = (value shl 7) or (b and 0x7F).toLong()
            if (b and 0x80 == 0) {
                return value
            }
        }
        return (value shl 8) or u8().toLong()
    }

    fun take(length: Int): ByteArray = data.copyOfRange(position, position + length).also { position += length }
}
