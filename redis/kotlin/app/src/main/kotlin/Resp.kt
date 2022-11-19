import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream

/**
 * Builds replies in the Redis wire format.
 *
 * Strings in this server are Latin-1, where every char is exactly one byte.
 * Clients can send any bytes at all, and this way they come back out untouched.
 */
object Resp {
    val OK: ByteArray = simple("OK")
    val NULL_BULK: ByteArray = bytes("$-1\r\n")
    val NULL_ARRAY: ByteArray = bytes("*-1\r\n")
    val EMPTY_ARRAY: ByteArray = bytes("*0\r\n")

    fun simple(text: String): ByteArray = bytes("+$text\r\n")

    fun error(message: String): ByteArray = bytes("-$message\r\n")

    fun integer(value: Long): ByteArray = bytes(":$value\r\n")

    fun integer(value: Int): ByteArray = integer(value.toLong())

    fun bulk(text: String?): ByteArray =
        if (text == null) NULL_BULK else bytes("$" + text.length + "\r\n" + text + "\r\n")

    fun array(items: List<ByteArray>): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(bytes("*" + items.size + "\r\n"))
        items.forEach { out.write(it) }
        return out.toByteArray()
    }

    /** An array of bulk strings. That's also exactly how a command looks on the wire. */
    fun bulkArray(items: Collection<String>): ByteArray = array(items.map { bulk(it) })

    fun concat(vararg parts: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        parts.forEach { out.write(it) }
        return out.toByteArray()
    }

    fun isError(reply: ByteArray?): Boolean = reply != null && reply.isNotEmpty() && reply[0] == '-'.code.toByte()

    fun bytes(text: String): ByteArray = text.toByteArray(Charsets.ISO_8859_1)

    fun string(bytes: ByteArray): String = String(bytes, Charsets.ISO_8859_1)
}

/** Reads commands off a connection, keeping count of the bytes for replication offsets. */
class RespReader(input: InputStream) {
    private val input = BufferedInputStream(input)

    var bytesRead: Long = 0
        private set

    /** The next command as a list of arguments, or null once the other side hangs up. */
    fun readCommand(): List<String>? {
        val first = read()
        if (first == -1) return null
        if (first != '*'.code) {
            // An "inline" command, which is what you get from typing into telnet or nc.
            val line = first.toChar() + readLine()
            return line.trim().split(Regex("\\s+")).filter { it.isNotEmpty() }
        }
        val count = readLine().toInt()
        val args = ArrayList<String>(maxOf(count, 0))
        repeat(count) {
            expect('$')
            val length = readLine().toInt()
            args.add(Resp.string(readExactly(length)))
            readExactly(2)
        }
        return args
    }

    /** One line, without its line ending. */
    fun readLine(): String {
        val line = StringBuilder()
        while (true) {
            val b = read()
            if (b == -1) throw EOFException("connection closed mid-line")
            if (b == '\n'.code) break
            line.append(b.toChar())
        }
        if (line.isNotEmpty() && line[line.length - 1] == '\r') line.setLength(line.length - 1)
        return line.toString()
    }

    /** The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing \r\n. */
    fun readSnapshot(): ByteArray {
        expect('$')
        return readExactly(readLine().toInt())
    }

    private fun read(): Int {
        val b = input.read()
        if (b >= 0) bytesRead++
        return b
    }

    private fun readExactly(length: Int): ByteArray {
        val data = input.readNBytes(length)
        if (data.size < length) throw EOFException("connection closed mid-value")
        bytesRead += length
        return data
    }

    private fun expect(expected: Char) {
        val b = read()
        if (b != expected.code) throw IOException("protocol error: expected '$expected' but got $b")
    }
}
