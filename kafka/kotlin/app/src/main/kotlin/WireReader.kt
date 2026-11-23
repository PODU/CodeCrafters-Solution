import java.nio.ByteBuffer

/**
 * Reads Kafka's primitive types from a byte buffer. Everything is big-endian.
 * "Compact" types belong to the newer flexible versions: their lengths are
 * unsigned varints holding length + 1, so 0 can mean null.
 */
class WireReader private constructor(private val buffer: ByteBuffer) {
    constructor(data: ByteArray) : this(ByteBuffer.wrap(data))
    constructor(data: ByteArray, offset: Int, length: Int) : this(ByteBuffer.wrap(data, offset, length))

    var position: Int
        get() = buffer.position()
        set(value) {
            buffer.position(value)
        }

    fun int8(): Byte = buffer.get()
    fun int16(): Short = buffer.getShort()
    fun int32(): Int = buffer.getInt()
    fun int64(): Long = buffer.getLong()
    fun uuid(): ByteArray = bytes(16)

    fun bytes(count: Int): ByteArray = ByteArray(count).also { buffer.get(it) }

    /** Seven bits per byte, low bits first. The top bit says another byte follows. */
    fun unsignedVarint(): Int = unsignedVarlong().toInt()

    private fun unsignedVarlong(): Long {
        var value = 0L
        var shift = 0
        while (true) {
            val b = buffer.get().toInt() and 0xFF
            value = value or ((b and 0x7F).toLong() shl shift)
            if (b and 0x80 == 0) return value
            shift += 7
        }
    }

    /** Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2... */
    fun varint(): Int {
        val raw = unsignedVarint()
        return (raw ushr 1) xor -(raw and 1)
    }

    fun varlong(): Long {
        val raw = unsignedVarlong()
        return (raw ushr 1) xor -(raw and 1L)
    }

    /** The old-style string: an int16 length, -1 for null. */
    fun nullableString(): String? {
        val length = int16().toInt()
        return if (length < 0) null else String(bytes(length), Charsets.UTF_8)
    }

    fun compactString(): String? {
        val length = unsignedVarint() - 1
        return if (length < 0) null else String(bytes(length), Charsets.UTF_8)
    }

    /** Number of elements in a compact array, or -1 for a null one. */
    fun compactArrayLength(): Int = unsignedVarint() - 1

    /** COMPACT_RECORDS: raw record batch bytes, possibly null. */
    fun compactBytes(): ByteArray? {
        val length = unsignedVarint() - 1
        return if (length < 0) null else bytes(length)
    }

    /** Tagged fields are optional extras. We don't use any, so we just step over them. */
    fun skipTaggedFields() {
        repeat(unsignedVarint()) {
            unsignedVarint() // tag
            bytes(unsignedVarint())
        }
    }
}
