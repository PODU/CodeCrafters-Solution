/**
 * Prints decoded bencode as compact JSON, the way the challenge expects (and the
 * way Gson does it, which the Java version used). Byte strings are read as UTF-8.
 */
object Json {
    fun write(value: Any): String = StringBuilder().also { append(it, value) }.toString()

    private fun append(out: StringBuilder, value: Any) {
        when (value) {
            is ByteArray -> string(out, String(value, Charsets.UTF_8))
            is Long -> out.append(value)
            is List<*> -> {
                out.append('[')
                value.forEachIndexed { i, item ->
                    if (i > 0) out.append(',')
                    append(out, item!!)
                }
                out.append(']')
            }
            is Map<*, *> -> {
                out.append('{')
                var first = true
                for ((key, item) in value) {
                    if (!first) out.append(',')
                    first = false
                    // Keys were kept as Latin-1 to preserve their bytes. Read those bytes as UTF-8 for display.
                    string(out, String((key as String).toByteArray(Charsets.ISO_8859_1), Charsets.UTF_8))
                    out.append(':')
                    append(out, item!!)
                }
                out.append('}')
            }
            else -> throw IllegalArgumentException("can't print a ${value::class.simpleName} as JSON")
        }
    }

    /** Escapes like Gson without HTML escaping: quotes, backslashes, control characters, and U+2028/U+2029. */
    private fun string(out: StringBuilder, text: String) {
        out.append('"')
        for (c in text) {
            when (c) {
                '"' -> out.append("\\\"")
                '\\' -> out.append("\\\\")
                '\t' -> out.append("\\t")
                '\b' -> out.append("\\b")
                '\n' -> out.append("\\n")
                '\r' -> out.append("\\r")
                '\u000C' -> out.append("\\f")
                ' ', ' ' -> out.append("\\u%04x".format(c.code))
                else -> if (c < ' ') out.append("\\u%04x".format(c.code)) else out.append(c)
            }
        }
        out.append('"')
    }
}
