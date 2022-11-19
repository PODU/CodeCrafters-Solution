/** Commands about the server itself rather than any data. */
class ServerCommands(private val config: Config, private val replication: Replication) {
    fun register(handlers: MutableMap<String, Handler>) {
        handlers["PING"] = ::ping
        handlers["ECHO"] = { _, args -> Resp.bulk(args[1]) }
        handlers["CONFIG"] = ::configGet
        handlers["INFO"] = { _, _ -> Resp.bulk(replication.info()) }
        // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
        handlers["COMMAND"] = { _, _ -> Resp.EMPTY_ARRAY }
    }

    private fun ping(client: Client, args: List<String>): ByteArray {
        if (client.isSubscribed) return Resp.bulkArray(listOf("pong", if (args.size > 1) args[1] else ""))
        return if (args.size > 1) Resp.bulk(args[1]) else Resp.simple("PONG")
    }

    private fun configGet(client: Client, args: List<String>): ByteArray {
        if (!args[1].equals("GET", ignoreCase = true)) {
            throw CommandError("ERR CONFIG subcommand '${args[1]}' isn't supported")
        }
        val pairs = ArrayList<String>()
        for (name in args.subList(2, args.size)) {
            val value = config[name] ?: continue
            pairs.add(name)
            pairs.add(value)
        }
        return Resp.bulkArray(pairs)
    }
}

/** Plain string keys, plus the commands that work on any key. */
class StringCommands(private val db: Database) {
    fun register(handlers: MutableMap<String, Handler>) {
        handlers["SET"] = ::set
        handlers["GET"] = { _, args -> Resp.bulk(db.typed<String>(args[1])) }
        handlers["DEL"] = ::del
        handlers["INCR"] = ::incr
        handlers["TYPE"] = { _, args -> Resp.simple(db.typeOf(args[1])) }
        handlers["KEYS"] = ::keys
    }

    private fun set(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val value = args[2]
        var deadline: Long? = null
        var i = 3
        while (i < args.size) {
            when (args[i].uppercase()) {
                "EX" -> deadline = System.currentTimeMillis() + args[++i].toLong() * 1000
                "PX" -> deadline = System.currentTimeMillis() + args[++i].toLong()
                else -> throw CommandError("ERR syntax error")
            }
            i++
        }
        db.put(key, value)
        db.expireAt(key, deadline)
        return Resp.OK
    }

    private fun del(client: Client, args: List<String>): ByteArray {
        if (args.size < 2) throw IndexOutOfBoundsException()
        return Resp.integer(args.subList(1, args.size).count { db.remove(it) })
    }

    private fun incr(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val current = db.typed<String>(key)
        val value = try {
            Math.addExact(current?.toLong() ?: 0L, 1L)
        } catch (e: NumberFormatException) {
            throw CommandError("ERR value is not an integer or out of range")
        } catch (e: ArithmeticException) {
            throw CommandError("ERR value is not an integer or out of range")
        }
        db.put(key, value.toString())
        return Resp.integer(value)
    }

    private fun keys(client: Client, args: List<String>): ByteArray {
        val pattern = globToRegex(args[1])
        return Resp.bulkArray(db.keys().filter { pattern.matches(it) })
    }

    companion object {
        /** Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape. */
        fun globToRegex(glob: String): Regex {
            val regex = StringBuilder()
            var i = 0
            while (i < glob.length) {
                when (val c = glob[i]) {
                    '*' -> regex.append(".*")
                    '?' -> regex.append('.')
                    '[' -> {
                        val close = glob.indexOf(']', i + 1)
                        if (close < 0) {
                            regex.append("\\[")
                        } else {
                            val set = glob.substring(i + 1, close).replace("\\", "\\\\")
                            regex.append('[').append(if (set.startsWith("^")) "\\" + set else set).append(']')
                            i = close
                        }
                    }
                    '\\' -> if (i + 1 < glob.length) regex.append(Regex.escape(glob[++i].toString()))
                    else -> regex.append(Regex.escape(c.toString()))
                }
                i++
            }
            return Regex(regex.toString(), RegexOption.DOT_MATCHES_ALL)
        }
    }
}

/**
 * Bitmaps aren't a type of their own. They're ordinary strings read and written
 * one bit at a time, and bit 0 is the highest bit of the first byte.
 */
class BitmapCommands(private val db: Database) {
    fun register(handlers: MutableMap<String, Handler>) {
        handlers["SETBIT"] = ::setBit
        handlers["GETBIT"] = ::getBit
        handlers["STRLEN"] = { _, args -> Resp.integer(bytesOf(args[1]).size) }
        handlers["BITCOUNT"] = ::bitCount
        handlers["BITOP"] = ::bitOp
    }

    private fun setBit(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val offset = parseOffset(args[2])
        val bit = args[3]
        if (bit != "0" && bit != "1") throw CommandError("ERR bit is not an integer or out of range")

        var bytes = bytesOf(key)
        val index = (offset ushr 3).toInt()
        if (index >= bytes.size) bytes = bytes.copyOf(index + 1) // new bytes come in as zeros
        val mask = 0x80 ushr (offset and 7).toInt()
        val previous = if (bytes[index].toInt() and mask != 0) 1 else 0
        bytes[index] = if (bit == "1") {
            (bytes[index].toInt() or mask).toByte()
        } else {
            (bytes[index].toInt() and mask.inv()).toByte()
        }
        db.put(key, Resp.string(bytes))
        return Resp.integer(previous)
    }

    private fun getBit(client: Client, args: List<String>): ByteArray {
        val bytes = bytesOf(args[1])
        val offset = parseOffset(args[2])
        val index = offset ushr 3
        if (index >= bytes.size) return Resp.integer(0)
        val mask = 0x80 ushr (offset and 7).toInt()
        return Resp.integer(if (bytes[index.toInt()].toInt() and mask != 0) 1 else 0)
    }

    private fun bitCount(client: Client, args: List<String>): ByteArray {
        val bytes = bytesOf(args[1])
        var start = 0
        var end = bytes.size - 1
        if (args.size >= 4) {
            // Byte positions, inclusive, and negative ones count back from the end.
            start = clamp(args[2].toLong(), bytes.size)
            end = minOf(clamp(args[3].toLong(), bytes.size), bytes.size - 1)
        }
        var count = 0
        for (i in start..end) count += Integer.bitCount(bytes[i].toInt() and 0xFF)
        return Resp.integer(count)
    }

    private fun bitOp(client: Client, args: List<String>): ByteArray {
        val operation = args[1].uppercase()
        val destination = args[2]
        val sources = args.subList(3, args.size)
        if (sources.isEmpty()) throw IndexOutOfBoundsException()
        if (operation == "NOT" && sources.size != 1) {
            throw CommandError("ERR BITOP NOT must be called with a single source key.")
        }
        if (operation !in setOf("AND", "OR", "XOR", "NOT")) throw CommandError("ERR syntax error")

        val inputs = sources.map { bytesOf(it) }
        val length = inputs.maxOf { it.size }
        val result = ByteArray(length)
        for (i in 0 until length) {
            // Shorter inputs act as if they were padded out with zero bytes.
            var combined = byteAt(inputs[0], i)
            for (input in inputs.drop(1)) {
                val b = byteAt(input, i)
                combined = when (operation) {
                    "AND" -> combined and b
                    "OR" -> combined or b
                    else -> combined xor b
                }
            }
            result[i] = (if (operation == "NOT") combined.inv() else combined).toByte()
        }

        if (length == 0) {
            db.remove(destination)
        } else {
            db.put(destination, Resp.string(result))
            db.expireAt(destination, null)
        }
        return Resp.integer(length)
    }

    private fun bytesOf(key: String): ByteArray = db.typed<String>(key)?.let { Resp.bytes(it) } ?: ByteArray(0)

    private fun byteAt(bytes: ByteArray, index: Int): Int = if (index < bytes.size) bytes[index].toInt() and 0xFF else 0

    private fun clamp(index: Long, length: Int): Int {
        val resolved = if (index < 0) index + length else index
        return resolved.coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
    }

    private fun parseOffset(text: String): Long {
        val offset = text.toLongOrNull()
        if (offset == null || offset < 0 || offset > MAX_OFFSET) {
            throw CommandError("ERR bit offset is not an integer or out of range")
        }
        return offset
    }

    companion object {
        // Real Redis stops at 512MB strings, which is 2^32 bits.
        private const val MAX_OFFSET = (1L shl 32) - 1
    }
}
