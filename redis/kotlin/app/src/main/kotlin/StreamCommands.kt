data class StreamId(val millis: Long, val sequence: Long) : Comparable<StreamId> {
    override fun compareTo(other: StreamId): Int =
        compareValuesBy(this, other, StreamId::millis, StreamId::sequence)

    override fun toString() = "$millis-$sequence"

    companion object {
        val ZERO = StreamId(0, 0)
        val MAX = StreamId(Long.MAX_VALUE, Long.MAX_VALUE)
    }
}

class StreamEntry(val id: StreamId, val fields: List<String>)

class Stream {
    val entries = ArrayList<StreamEntry>()
    var lastId = StreamId.ZERO
}

class StreamCommands(private val db: Database) {
    fun register(handlers: MutableMap<String, Handler>) {
        handlers["XADD"] = ::add
        handlers["XRANGE"] = ::range
        handlers["XREAD"] = ::read
    }

    private fun add(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val fields = args.subList(3, args.size).toList()
        if (fields.isEmpty() || fields.size % 2 != 0) throw IndexOutOfBoundsException()

        val existing = db.typed<Stream>(key)
        // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
        val id = nextId(args[2], existing?.lastId ?: StreamId.ZERO)
        val stream = existing ?: Stream().also { db.put(key, it) }
        stream.entries.add(StreamEntry(id, fields))
        stream.lastId = id
        db.touch(key)
        return Resp.bulk(id.toString())
    }

    private fun range(client: Client, args: List<String>): ByteArray {
        val stream = db.typed<Stream>(args[1])
        val start = parseBound(args[2], isEnd = false)
        val end = parseBound(args[3], isEnd = true)
        if (stream == null) return Resp.EMPTY_ARRAY
        return Resp.array(stream.entries.filter { it.id >= start && it.id <= end }.map { encode(it) })
    }

    /** XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ... */
    private fun read(client: Client, args: List<String>): ByteArray {
        var blockMillis: Long? = null
        var streamsAt = -1
        var i = 1
        while (i < args.size && streamsAt < 0) {
            when (args[i].uppercase()) {
                "BLOCK" -> blockMillis = args[++i].toLong()
                "COUNT" -> i++ // accepted, but we always return everything
                "STREAMS" -> streamsAt = i
                else -> throw CommandError("ERR syntax error")
            }
            i++
        }
        val remaining = args.size - streamsAt - 1
        if (streamsAt < 0 || remaining == 0 || remaining % 2 != 0) {
            throw CommandError("ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.")
        }

        val count = remaining / 2
        val keys = args.subList(streamsAt + 1, streamsAt + 1 + count)
        val after = keys.mapIndexed { index, key ->
            val id = args[streamsAt + 1 + count + index]
            // $ means "only what arrives from now on", so pin it to today's last ID.
            if (id == "$") db.typed<Stream>(key)?.lastId ?: StreamId.ZERO else parseBound(id, isEnd = false)
        }

        val deadline = if (blockMillis == null || blockMillis == 0L) Long.MAX_VALUE else System.currentTimeMillis() + blockMillis
        try {
            while (true) {
                val found = newEntries(keys, after)
                if (found.isNotEmpty()) return Resp.array(found)
                if (blockMillis == null || deadline - System.currentTimeMillis() <= 0) return Resp.NULL_ARRAY
                db.awaitChange(deadline)
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            return Resp.NULL_ARRAY
        }
    }

    private fun newEntries(keys: List<String>, after: List<StreamId>): List<ByteArray> {
        val result = ArrayList<ByteArray>()
        keys.forEachIndexed { i, key ->
            val stream = db.typed<Stream>(key) ?: return@forEachIndexed
            val entries = stream.entries.filter { it.id > after[i] }.map { encode(it) }
            if (entries.isNotEmpty()) result.add(Resp.array(listOf(Resp.bulk(key), Resp.array(entries))))
        }
        return result
    }

    companion object {
        /** Handles the three ways to give an ID: 5-3, 5-* and *. */
        private fun nextId(requested: String, last: StreamId): StreamId {
            val id = if (requested == "*") {
                val millis = maxOf(System.currentTimeMillis(), last.millis)
                StreamId(millis, if (millis == last.millis) last.sequence + 1 else 0)
            } else {
                val dash = requested.indexOf('-')
                val millis = parsePart(if (dash < 0) requested else requested.substring(0, dash))
                val sequence = if (dash < 0) "0" else requested.substring(dash + 1)
                if (sequence == "*") {
                    // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
                    StreamId(millis, if (millis == last.millis) last.sequence + 1 else if (millis == 0L) 1 else 0)
                } else {
                    StreamId(millis, parsePart(sequence))
                }
            }

            if (id == StreamId.ZERO) throw CommandError("ERR The ID specified in XADD must be greater than 0-0")
            if (id <= last) {
                throw CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item")
            }
            return id
        }

        /** Range ends: - and + for the very start and end, and a bare time means all of its sequences. */
        private fun parseBound(text: String, isEnd: Boolean): StreamId {
            if (text == "-") return StreamId.ZERO
            if (text == "+") return StreamId.MAX
            val dash = text.indexOf('-')
            if (dash < 0) return StreamId(parsePart(text), if (isEnd) Long.MAX_VALUE else 0)
            return StreamId(parsePart(text.substring(0, dash)), parsePart(text.substring(dash + 1)))
        }

        private fun parsePart(text: String): Long {
            val value = text.toLongOrNull()
            if (value == null || value < 0) {
                throw CommandError("ERR Invalid stream ID specified as stream command argument")
            }
            return value
        }

        private fun encode(entry: StreamEntry): ByteArray =
            Resp.array(listOf(Resp.bulk(entry.id.toString()), Resp.bulkArray(entry.fields)))
    }
}
