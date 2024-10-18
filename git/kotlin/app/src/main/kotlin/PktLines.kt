import java.io.ByteArrayOutputStream

/**
 * Git's pkt-line framing: four hex digits giving the length (including those
 * four digits), then the data. "0000" is a flush packet that marks the end of
 * a section, and it carries no data.
 */
class PktLines(private val data: ByteArray) {
    private var position = 0

    val hasMore: Boolean get() = position + 4 <= data.size

    /** The next line's data, or null for a flush packet. */
    fun next(): ByteArray? {
        val length = String(data, position, 4, Charsets.US_ASCII).toIntOrNull(16)
            ?: throw GitException("malformed pkt-line at byte $position")
        if (length == 0) {
            position += 4
            return null
        }
        if (length < 4 || position + length > data.size) {
            throw GitException("malformed pkt-line at byte $position")
        }
        return data.copyOfRange(position + 4, position + length).also { position += length }
    }

    /** Whatever comes after the lines read so far. The packfile, after the upload-pack NAK. */
    fun rest(): ByteArray = data.copyOfRange(position, data.size)
}

fun ByteArrayOutputStream.writePktLine(line: String) {
    val bytes = line.toByteArray()
    write("%04x".format(bytes.size + 4).toByteArray(Charsets.US_ASCII))
    write(bytes)
}

fun ByteArrayOutputStream.writePktFlush() {
    write("0000".toByteArray(Charsets.US_ASCII))
}
