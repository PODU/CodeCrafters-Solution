import kotlin.math.ceil

class ListCommands(private val db: Database, private val writeLog: (List<String>) -> Unit) {
    // Clients blocked in BLPOP, per key, in the order they started waiting.
    // Whoever has waited longest gets the next element.
    private val waiting = HashMap<String, ArrayDeque<Any>>()

    fun register(handlers: MutableMap<String, Handler>) {
        handlers["RPUSH"] = { _, args -> push(args, atFront = false) }
        handlers["LPUSH"] = { _, args -> push(args, atFront = true) }
        handlers["LRANGE"] = ::range
        handlers["LLEN"] = { _, args -> Resp.integer(list(args[1])?.size ?: 0) }
        handlers["LPOP"] = ::pop
        handlers["BLPOP"] = ::blockingPop
    }

    private fun push(args: List<String>, atFront: Boolean): ByteArray {
        val key = args[1]
        val values = args.subList(2, args.size)
        if (values.isEmpty()) throw IndexOutOfBoundsException()

        val list = list(key) ?: ArrayList<String>().also { db.put(key, it) }
        for (value in values) {
            if (atFront) list.add(0, value) else list.add(value) // LPUSH a b c gives c b a, like Redis
        }
        db.touch(key)
        return Resp.integer(list.size)
    }

    private fun range(client: Client, args: List<String>): ByteArray {
        val list = list(args[1]) ?: return Resp.EMPTY_ARRAY
        val bounds = resolveRange(args[2].toLong(), args[3].toLong(), list.size) ?: return Resp.EMPTY_ARRAY
        return Resp.bulkArray(list.subList(bounds.first, bounds.last + 1))
    }

    private fun pop(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val list = list(key)
        if (args.size < 3) return Resp.bulk(list?.let { removeFirst(key, it, 1)[0] })

        val count = args[2].toInt()
        if (count < 0) throw CommandError("ERR value is out of range, must be positive")
        return if (list == null) Resp.NULL_ARRAY else Resp.bulkArray(removeFirst(key, list, count))
    }

    private fun blockingPop(client: Client, args: List<String>): ByteArray {
        if (args.size < 3) throw IndexOutOfBoundsException()
        val keys = args.subList(1, args.size - 1)
        val seconds = args.last().toDoubleOrNull() ?: throw CommandError("ERR timeout is not a float or out of range")
        if (seconds < 0) throw CommandError("ERR timeout is negative")

        val ticket = Any()
        keys.forEach { waiting.getOrPut(it) { ArrayDeque() }.addLast(ticket) }
        val deadline = if (seconds == 0.0) Long.MAX_VALUE else System.currentTimeMillis() + ceil(seconds * 1000).toLong()
        try {
            while (true) {
                for (key in keys) {
                    val list = list(key)
                    if (list != null && waiting[key]?.firstOrNull() === ticket) {
                        val value = removeFirst(key, list, 1)[0]
                        // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                        writeLog(listOf("LPOP", key))
                        return Resp.bulkArray(listOf(key, value))
                    }
                }
                if (deadline != Long.MAX_VALUE && deadline - System.currentTimeMillis() <= 0) return Resp.NULL_ARRAY
                db.awaitChange(deadline)
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            return Resp.NULL_ARRAY
        } finally {
            for (key in keys) {
                val queue = waiting[key] ?: continue
                queue.remove(ticket)
                if (queue.isEmpty()) waiting.remove(key)
            }
            db.wakeWaiters() // the next client in line may be able to go now
        }
    }

    private fun removeFirst(key: String, list: MutableList<String>, count: Int): List<String> {
        val taken = ArrayList(list.subList(0, minOf(count, list.size)))
        list.subList(0, taken.size).clear()
        if (list.isEmpty()) db.remove(key) else db.touch(key) // Redis never keeps an empty list around
        return taken
    }

    private fun list(key: String): MutableList<String>? = db.typed<MutableList<String>>(key)

    companion object {
        /**
         * Turns Redis-style inclusive start and stop indexes, where negative values
         * count back from the end, into real ones. Null means the range is empty.
         */
        fun resolveRange(start: Long, stop: Long, length: Int): IntRange? {
            val from = if (start < 0) maxOf(0L, length + start) else start
            val to = minOf(if (stop < 0) length + stop else stop, length - 1L)
            if (from >= length || from > to) return null
            return from.toInt()..to.toInt()
        }
    }
}
