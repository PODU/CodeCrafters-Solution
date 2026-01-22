import java.io.ByteArrayOutputStream
import java.util.TreeMap

/**
 * Bencode, the format torrent files and trackers use. Decoded values are:
 *   strings      -> ByteArray (they're often binary, like piece hashes)
 *   integers     -> Long
 *   lists        -> List<Any>
 *   dictionaries -> TreeMap<String, Any>, keys in Latin-1 so every byte survives
 *
 * Dictionaries are sorted maps, so re-encoding gives back the exact bytes. The
 * info hash depends on that.
 */
class Bencode private constructor(private val data: ByteArray) {
    private var position = 0

    private fun next(): Any {
        if (position >= data.size) throw IllegalArgumentException("unexpected end of bencoded data")
        val type = data[position].toInt().toChar()
        return when (type) {
            'i' -> {
                position++
                readUntil('e').toLong()
            }
            'l' -> {
                position++
                val list = ArrayList<Any>()
                while (peek() != 'e') list.add(next())
                position++
                list
            }
            'd' -> {
                position++
                val dictionary = TreeMap<String, Any>()
                while (peek() != 'e') {
                    val key = String(next() as ByteArray, Charsets.ISO_8859_1)
                    dictionary[key] = next()
                }
                position++
                dictionary
            }
            in '0'..'9' -> {
                val length = readUntil(':').toInt()
                if (position + length > data.size) throw IllegalArgumentException("string runs past the end of the data")
                data.copyOfRange(position, position + length).also { position += length }
            }
            else -> throw IllegalArgumentException("unexpected byte '$type' at position $position")
        }
    }

    private fun peek(): Char {
        if (position >= data.size) throw IllegalArgumentException("unexpected end of bencoded data")
        return data[position].toInt().toChar()
    }

    private fun readUntil(terminator: Char): String {
        val start = position
        while (peek() != terminator) position++
        return String(data, start, position++ - start, Charsets.US_ASCII)
    }

    companion object {
        fun decode(data: ByteArray): Any {
            val decoder = Bencode(data)
            val value = decoder.next()
            if (decoder.position != data.size) {
                throw IllegalArgumentException("trailing data after bencoded value at byte ${decoder.position}")
            }
            return value
        }

        /** Decodes one value from the start, and says where it ended. Some messages have raw bytes after it. */
        fun decodePrefix(data: ByteArray): Pair<Any, Int> {
            val decoder = Bencode(data)
            return decoder.next() to decoder.position
        }

        fun encode(value: Any): ByteArray = ByteArrayOutputStream().also { write(value, it) }.toByteArray()

        private fun write(value: Any, out: ByteArrayOutputStream) {
            when (value) {
                is ByteArray -> {
                    out.writeBytes("${value.size}:".toByteArray(Charsets.US_ASCII))
                    out.writeBytes(value)
                }
                is String -> write(value.toByteArray(Charsets.ISO_8859_1), out)
                is Long -> out.writeBytes("i${value}e".toByteArray(Charsets.US_ASCII))
                is Int -> write(value.toLong(), out)
                is List<*> -> {
                    out.write('l'.code)
                    value.forEach { write(it!!, out) }
                    out.write('e'.code)
                }
                is Map<*, *> -> {
                    out.write('d'.code)
                    // Bencode wants keys in byte order. Sorting Latin-1 strings gives exactly that.
                    TreeMap(value.mapKeys { it.key as String }).forEach { (key, item) ->
                        write(key, out)
                        write(item!!, out)
                    }
                    out.write('e'.code)
                }
                else -> throw IllegalArgumentException("can't bencode a ${value::class.simpleName}")
            }
        }
    }
}
