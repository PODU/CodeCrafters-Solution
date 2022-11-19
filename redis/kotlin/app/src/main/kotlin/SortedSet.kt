import java.math.BigDecimal
import java.util.TreeSet

/** Members ordered by score, with ties broken alphabetically. */
class SortedSet {
    private data class Member(val score: Double, val name: String)

    // Two views of the same members: one to look up a score, one to keep the order.
    private val scores = HashMap<String, Double>()
    private val ordered = TreeSet(compareBy<Member>({ it.score }, { it.name }))

    /** True when the member is new, false when only its score changed. */
    fun add(name: String, score: Double): Boolean {
        val previous = scores.put(name, score)
        if (previous != null) ordered.remove(Member(previous, name))
        ordered.add(Member(score, name))
        return previous == null
    }

    fun remove(name: String): Boolean {
        val score = scores.remove(name) ?: return false
        ordered.remove(Member(score, name))
        return true
    }

    fun score(name: String): Double? = scores[name]

    /** Zero-based position, or null when the member isn't here. */
    fun rank(name: String): Int? {
        val score = scores[name] ?: return null
        return ordered.headSet(Member(score, name)).size
    }

    val size: Int get() = scores.size

    /** Names from position start to stop, both included. */
    fun range(positions: IntRange): List<String> =
        ordered.asSequence().drop(positions.first).take(positions.last - positions.first + 1).map { it.name }.toList()

    fun entries(): Map<String, Double> = scores
}

class SortedSetCommands(private val db: Database) {
    fun register(handlers: MutableMap<String, Handler>) {
        handlers["ZADD"] = ::add
        handlers["ZRANK"] = { _, args ->
            val rank = db.typed<SortedSet>(args[1])?.rank(args[2])
            if (rank == null) Resp.NULL_BULK else Resp.integer(rank)
        }
        handlers["ZRANGE"] = ::range
        handlers["ZCARD"] = { _, args -> Resp.integer(db.typed<SortedSet>(args[1])?.size ?: 0) }
        handlers["ZSCORE"] = { _, args ->
            Resp.bulk(db.typed<SortedSet>(args[1])?.score(args[2])?.let { formatNumber(it) })
        }
        handlers["ZREM"] = ::remove
    }

    private fun add(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val pairs = args.subList(2, args.size)
        if (pairs.isEmpty() || pairs.size % 2 != 0) throw IndexOutOfBoundsException()

        // Parse every score first so a bad one leaves the set untouched.
        val scores = (0 until pairs.size / 2).map { parseScore(pairs[it * 2]) }
        val set = db.typed<SortedSet>(key) ?: SortedSet().also { db.put(key, it) }
        val added = scores.indices.count { set.add(pairs[it * 2 + 1], scores[it]) }
        db.touch(key)
        return Resp.integer(added)
    }

    private fun range(client: Client, args: List<String>): ByteArray {
        val set = db.typed<SortedSet>(args[1]) ?: return Resp.EMPTY_ARRAY
        val bounds = ListCommands.resolveRange(args[2].toLong(), args[3].toLong(), set.size)
            ?: return Resp.EMPTY_ARRAY
        return Resp.bulkArray(set.range(bounds))
    }

    private fun remove(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val set = db.typed<SortedSet>(key) ?: return Resp.integer(0)
        val removed = args.subList(2, args.size).count { set.remove(it) }
        if (set.size == 0) db.remove(key) else if (removed > 0) db.touch(key)
        return Resp.integer(removed)
    }

    companion object {
        private fun parseScore(text: String): Double = when (text.lowercase()) {
            "inf", "+inf" -> Double.POSITIVE_INFINITY
            "-inf" -> Double.NEGATIVE_INFINITY
            else -> text.toDoubleOrNull()?.takeIf { !it.isNaN() } ?: throw CommandError("ERR value is not a valid float")
        }

        /**
         * Prints a double the way Redis does: no exponent, no trailing ".0", and just
         * enough digits to read back the same number. Geo scores like 3663832614298053
         * have to come out whole, not as 3.663832614298053E15.
         */
        fun formatNumber(value: Double): String {
            if (value.isInfinite()) return if (value > 0) "inf" else "-inf"
            if (value == Math.rint(value) && Math.abs(value) < 1e17) return value.toLong().toString()
            return BigDecimal(value.toString()).stripTrailingZeros().toPlainString()
        }
    }
}
