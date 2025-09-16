import java.math.BigDecimal
import java.util.Arrays

/** Comparing and printing column values (null, Long, Double, String or ByteArray). */
object Values {
    /**
     * SQLite's sort order: NULL, then numbers, then text, then blobs. Text
     * compares byte by byte as UTF-8, which is the default BINARY collation.
     */
    fun compare(a: Any?, b: Any?): Int {
        val classA = sortClass(a)
        val classB = sortClass(b)
        if (classA != classB) {
            return classA.compareTo(classB)
        }
        return when (a) {
            null -> 0
            is Long if b is Long -> a.compareTo(b)
            is Number -> a.toDouble().compareTo((b as Number).toDouble())
            is String -> Arrays.compareUnsigned(a.toByteArray(Charsets.UTF_8), (b as String).toByteArray(Charsets.UTF_8))
            is ByteArray -> Arrays.compareUnsigned(a, b as ByteArray)
            else -> throw IllegalArgumentException("can't compare $a")
        }
    }

    private fun sortClass(value: Any?): Int = when (value) {
        null -> 0
        is Number -> 1
        is String -> 2
        else -> 3
    }

    /**
     * Comparison for WHERE. Like SQLite comparing a text column with a number,
     * text that looks like a number is compared as one.
     */
    fun compareLoosely(a: Any?, b: Any?): Int {
        if (a is Number && b is String) {
            return compare(a, asNumber(b) ?: b)
        }
        if (a is String && b is Number) {
            return compare(asNumber(a) ?: a, b)
        }
        return compare(a, b)
    }

    private fun asNumber(text: String): Number? {
        val stripped = text.trim(Character::isWhitespace)
        return stripped.toLongOrNull() ?: stripped.toDoubleOrNull()
    }

    /** Formats a value the way the sqlite3 shell prints it: NULL as nothing at all. */
    fun format(value: Any?): String = when (value) {
        null -> ""
        is Double -> formatReal(value)
        is ByteArray -> String(value, Charsets.UTF_8)
        else -> value.toString()
    }

    private fun formatReal(d: Double): String {
        if (d.isInfinite()) {
            return if (d > 0) "Inf" else "-Inf"
        }
        // Whole numbers keep a ".0", as in SQLite. Otherwise, print the fewest
        // digits that still give back the same double.
        if (d == Math.rint(d) && Math.abs(d) < 1e15) {
            return "${d.toLong()}.0"
        }
        return BigDecimal.valueOf(d).toString()
    }
}
