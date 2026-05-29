/**
 * A small backtracking regex engine. It understands literals, `.`, `\d`, `\w`, `\s`
 * (and their opposites), `[classes]`, `^` and `$`, groups with `|`, the quantifiers
 * `*` `+` `?` `{n}` `{n,}` `{n,m}`, and backreferences like `\1`.
 *
 * Matching is continuation-passing: each node matches what it can and then hands the
 * rest of the line to "whatever comes next". When that fails, the node tries its next
 * option. That gets greedy quantifiers and backreferences right without special cases.
 *
 * Text is matched as Unicode code points, so `.` never splits a character in two.
 */
class Pattern private constructor(private val root: Node, private val groupCount: Int) {

    /** The state of one matching attempt: the text, plus what each group captured. */
    private class Attempt(val text: IntArray, groupCount: Int) {
        val groupStart = IntArray(groupCount + 1) { -1 }
        val groupEnd = IntArray(groupCount + 1)
    }

    private sealed interface Node {
        fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean): Boolean
    }

    /** Anything that consumes exactly one character. */
    private class CharTest(val accepts: (Int) -> Boolean) : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean) =
            position < attempt.text.size && accepts(attempt.text[position]) && next(position + 1)
    }

    private object StartOfLine : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean) =
            position == 0 && next(position)
    }

    private object EndOfLine : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean) =
            position == attempt.text.size && next(position)
    }

    private class Sequence(val parts: List<Node>) : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean) =
            matchFrom(0, attempt, position, next)

        private fun matchFrom(index: Int, attempt: Attempt, position: Int, next: (Int) -> Boolean): Boolean {
            if (index == parts.size) return next(position)
            return parts[index].match(attempt, position) { after -> matchFrom(index + 1, attempt, after, next) }
        }
    }

    private class Alternation(val options: List<Node>) : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean) =
            options.any { it.match(attempt, position, next) }
    }

    /** A (...) group, which remembers what it matched for backreferences. */
    private class Group(val number: Int, val body: Node) : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean): Boolean {
            val previousStart = attempt.groupStart[number]
            val previousEnd = attempt.groupEnd[number]
            return body.match(attempt, position) { after ->
                attempt.groupStart[number] = position
                attempt.groupEnd[number] = after
                if (next(after)) {
                    true
                } else {
                    // This path failed, so what it captured mustn't leak into the next one we try.
                    attempt.groupStart[number] = previousStart
                    attempt.groupEnd[number] = previousEnd
                    false
                }
            }
        }
    }

    /** \1, \2 and so on: the exact text a group matched earlier. */
    private class Backreference(val number: Int) : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean): Boolean {
            val start = attempt.groupStart[number]
            if (start < 0) return false // the group hasn't matched anything yet
            val length = attempt.groupEnd[number] - start
            if (position + length > attempt.text.size) return false
            for (i in 0 until length) {
                if (attempt.text[position + i] != attempt.text[start + i]) return false
            }
            return next(position + length)
        }
    }

    /** body{min,max}, greedy: take as many as possible, then give them back one at a time. */
    private class Repeat(val body: Node, val min: Int, val max: Int) : Node {
        override fun match(attempt: Attempt, position: Int, next: (Int) -> Boolean) =
            matchCount(0, attempt, position, next)

        private fun matchCount(count: Int, attempt: Attempt, position: Int, next: (Int) -> Boolean): Boolean {
            if (count < max && body.match(attempt, position) { after ->
                    // A repetition that matched nothing would loop forever, so it only
                    // counts while we still owe the minimum.
                    (after != position || count < min) && matchCount(count + 1, attempt, after, next)
                }
            ) {
                return true
            }
            return count >= min && next(position)
        }
    }

    /**
     * Finds the leftmost match that starts at or after [from], and returns its
     * start and end, or null if there's none. Among matches starting at the same
     * place, the first one the pattern reaches wins.
     */
    fun find(text: IntArray, from: Int): Match? {
        for (start in from..text.size) {
            var end = start
            if (root.match(Attempt(text, groupCount), start) { position -> end = position; true }) {
                return Match(start, end)
            }
        }
        return null
    }

    /** Where a match starts and ends, end exclusive. */
    data class Match(val start: Int, val end: Int)

    class PatternException(message: String) : IllegalArgumentException(message)

    companion object {
        fun compile(pattern: String): Pattern {
            val parser = Parser(pattern.codePoints().toArray())
            val root = parser.parseAlternation()
            if (parser.position < parser.pattern.size) throw PatternException("Unmatched ) or \\)")
            if (parser.maxBackreference > parser.groupCount) throw PatternException("Invalid back reference")
            return Pattern(root, parser.groupCount)
        }
    }

    private class Parser(val pattern: IntArray) {
        var position = 0
        var groupCount = 0
        var maxBackreference = 0

        private fun peek(): Int = if (position < pattern.size) pattern[position] else -1

        /** a|b|c, up to a closing ) or the end of the pattern. */
        fun parseAlternation(): Node {
            val options = mutableListOf(parseSequence())
            while (peek() == '|'.code) {
                position++
                options.add(parseSequence())
            }
            return options.singleOrNull() ?: Alternation(options)
        }

        private fun parseSequence(): Node {
            val parts = mutableListOf<Node>()
            while (position < pattern.size && peek() != '|'.code && peek() != ')'.code) {
                parts.add(parseQuantifiers(parseAtom()))
            }
            return parts.singleOrNull() ?: Sequence(parts)
        }

        private fun parseQuantifiers(first: Node): Node {
            var atom = first
            while (position < pattern.size) {
                when (peek()) {
                    '*'.code -> atom = Repeat(atom, 0, Int.MAX_VALUE)
                    '+'.code -> atom = Repeat(atom, 1, Int.MAX_VALUE)
                    '?'.code -> atom = Repeat(atom, 0, 1)
                    '{'.code -> {
                        // Not a real quantifier, so the { stays an ordinary character.
                        val bounds = parseBraces() ?: return atom
                        atom = Repeat(atom, bounds.first, bounds.second)
                        continue
                    }
                    else -> return atom
                }
                position++
            }
            return atom
        }

        private fun readNumber(start: Int): Pair<Int, Int>? {
            var cursor = start
            var value = 0L
            while (cursor < pattern.size && pattern[cursor] in '0'.code..'9'.code) {
                value = minOf(value * 10 + (pattern[cursor] - '0'.code), Int.MAX_VALUE.toLong())
                cursor++
            }
            return if (cursor == start) null else value.toInt() to cursor
        }

        /** {n}, {n,} or {n,m}. Leaves the position alone and returns null if it's none of those. */
        private fun parseBraces(): Pair<Int, Int>? {
            val (min, afterMin) = readNumber(position + 1) ?: return null
            var cursor = afterMin
            var max = min
            if (cursor < pattern.size && pattern[cursor] == ','.code) {
                cursor++
                val upper = readNumber(cursor)
                if (upper == null) {
                    max = Int.MAX_VALUE // {n,} has no upper limit
                } else {
                    max = upper.first
                    cursor = upper.second
                }
            }
            if (cursor >= pattern.size || pattern[cursor] != '}'.code) return null
            if (max < min) throw PatternException("Invalid content of \\{\\}")
            position = cursor + 1
            return min to max
        }

        private fun parseAtom(): Node {
            val c = pattern[position++]
            return when (c) {
                '('.code -> {
                    val number = ++groupCount // numbered by where the ( is, so outer groups come first
                    val body = parseAlternation()
                    if (peek() != ')'.code) throw PatternException("Unmatched ( or \\(")
                    position++
                    Group(number, body)
                }
                '['.code -> parseClass()
                '.'.code -> CharTest { it != '\n'.code }
                '^'.code -> StartOfLine
                '$'.code -> EndOfLine
                '\\'.code -> {
                    if (position >= pattern.size) throw PatternException("Trailing backslash")
                    val escaped = pattern[position++]
                    if (escaped in '1'.code..'9'.code) {
                        val number = escaped - '0'.code
                        maxBackreference = maxOf(maxBackreference, number)
                        Backreference(number)
                    } else {
                        CharTest(shorthandClass(escaped) ?: { ch: Int -> ch == escaped })
                    }
                }
                else -> CharTest { it == c }
            }
        }

        /** [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets. */
        private fun parseClass(): Node {
            val negated = peek() == '^'.code
            if (negated) position++

            val members = mutableListOf<(Int) -> Boolean>()
            var first = true
            while (true) {
                if (position >= pattern.size) throw PatternException("Unmatched [, [^, [:, [., or [=")
                val c = pattern[position++]
                if (c == ']'.code && !first) break // a ] straight after [ or [^ is just a character
                first = false

                if (c == '\\'.code && position < pattern.size) {
                    val escaped = pattern[position++]
                    members.add(shorthandClass(escaped) ?: { ch: Int -> ch == escaped })
                } else if (peek() == '-'.code && position + 1 < pattern.size && pattern[position + 1] != ']'.code) {
                    val to = pattern[position + 1]
                    position += 2
                    members.add { ch: Int -> ch in c..to }
                } else {
                    members.add { ch: Int -> ch == c }
                }
            }
            return CharTest { ch -> members.any { it(ch) } != negated }
        }
    }
}

// ASCII only, like grep in the C locale: \w doesn't cover accented letters.
private fun isDigit(ch: Int) = ch in '0'.code..'9'.code

private fun isWord(ch: Int) =
    ch == '_'.code || isDigit(ch) || ch in 'a'.code..'z'.code || ch in 'A'.code..'Z'.code

private fun isSpace(ch: Int) = ch == ' '.code || ch in 0x09..0x0D

/** The class a letter after a backslash stands for, or null if it's just a literal. */
private fun shorthandClass(letter: Int): ((Int) -> Boolean)? = when (letter) {
    'd'.code -> ({ ch: Int -> isDigit(ch) })
    'D'.code -> ({ ch: Int -> !isDigit(ch) })
    'w'.code -> ({ ch: Int -> isWord(ch) })
    'W'.code -> ({ ch: Int -> !isWord(ch) })
    's'.code -> ({ ch: Int -> isSpace(ch) })
    'S'.code -> ({ ch: Int -> !isSpace(ch) })
    else -> null
}
