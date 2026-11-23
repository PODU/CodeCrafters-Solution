import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/** Writes Kafka's primitive types. The mirror image of WireReader. */
class WireWriter {
    private val out = ByteArrayOutputStream()

    fun int8(value: Int) = apply { out.write(value) }
    fun bool(value: Boolean) = int8(if (value) 1 else 0)
    fun int16(value: Int) = bytes(ByteBuffer.allocate(2).putShort(value.toShort()).array())
    fun int16(value: Short) = int16(value.toInt())
    fun int32(value: Int) = bytes(ByteBuffer.allocate(4).putInt(value).array())
    fun int64(value: Long) = bytes(ByteBuffer.allocate(8).putLong(value).array())
    fun bytes(bytes: ByteArray) = apply { out.write(bytes) }
    fun uuid(uuid: ByteArray) = bytes(uuid)

    fun unsignedVarint(value: Int) = apply {
        var v = value
        while (v and 0x7F.inv() != 0) {
            out.write((v and 0x7F) or 0x80)
            v = v ushr 7
        }
        out.write(v)
    }

    fun compactString(text: String?): WireWriter =
        if (text == null) unsignedVarint(0) else compactBytes(text.toByteArray(Charsets.UTF_8))

    /** COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1. */
    fun compactBytes(bytes: ByteArray?): WireWriter =
        if (bytes == null) unsignedVarint(0) else unsignedVarint(bytes.size + 1).bytes(bytes)

    fun <T> compactArray(items: List<T>, writeItem: WireWriter.(T) -> Unit) = apply {
        unsignedVarint(items.size + 1)
        items.forEach { writeItem(it) }
    }

    fun compactInt32Array(items: List<Int>) = compactArray(items) { int32(it) }

    /** An empty set of tagged fields, which ends every flexible-version structure. */
    fun emptyTaggedFields() = unsignedVarint(0)

    fun toByteArray(): ByteArray = out.toByteArray()
}
