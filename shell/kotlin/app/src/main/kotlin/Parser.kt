/** fd is 1 for stdout and 2 for stderr. */
data class Redirection(val fd: Int, val target: String, val append: Boolean)

data class Command(val argv: List<String>, val redirections: List<Redirection>)

/** A whole input line: one command, or several joined by pipes, maybe ending in &. */
data class ParsedLine(val commands: List<Command>, val background: Boolean)

class ShellSyntaxError(val token: String) : Exception("syntax error near unexpected token `$token'")

private fun isNameChar(c: Char) = c == '_' || c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9'

fun isValidName(name: String) = name.isNotEmpty() && !name[0].isDigit() && name.all(::isNameChar)

/**
 * Turns a line into commands, handling quotes, escapes, $VAR expansion and the |, & and >
 * operators in a single pass. Expansion has to happen here because whether a value gets
 * split into words depends on the quotes around it.
 */
class Parser private constructor(private val input: String, private val lookup: (String) -> String?) {
    private var pos = 0
    private val word = StringBuilder()
    private var inWord = false
    private var plain = true // the current word has no quotes, escapes or expansions

    private val commands = mutableListOf<Command>()
    private var argv = mutableListOf<String>()
    private var redirections = mutableListOf<Redirection>()
    private var hasContent = false

    // Set after something like 2>> while we wait for the file name.
    private var expectingTarget = false
    private var targetFd = 1
    private var targetAppend = false
    private var background = false

    companion object {
        fun parse(line: String, lookup: (String) -> String?): ParsedLine = Parser(line, lookup).run()
    }

    private fun run(): ParsedLine {
        while (pos < input.length) {
            when (val c = input[pos]) {
                '\'' -> singleQuoted()
                '"' -> doubleQuoted()
                '\\' -> escape()
                '$' -> expansion(quoted = false)
                '|' -> pipe()
                '&' -> ampersand()
                '>' -> redirection()
                '~' -> tilde()
                else -> {
                    if (c.isWhitespace()) {
                        endWord()
                    } else {
                        startWord()
                        word.append(c)
                    }
                    pos++
                }
            }
        }

        endWord()
        if (expectingTarget) throw ShellSyntaxError("newline")
        if (hasContent) {
            endCommand()
        } else if (commands.isNotEmpty()) {
            throw ShellSyntaxError("newline") // the line ended right after a |
        }
        return ParsedLine(commands, background)
    }

    private fun singleQuoted() {
        startQuotedWord()
        val close = input.indexOf('\'', pos + 1)
        val end = if (close < 0) input.length else close
        word.append(input, pos + 1, end)
        pos = end + 1
    }

    private fun doubleQuoted() {
        startQuotedWord()
        pos++
        while (pos < input.length && input[pos] != '"') {
            val c = input[pos]
            if (c == '\\' && pos + 1 < input.length && input[pos + 1] in "\"\\\$`\n") {
                word.append(input[pos + 1])
                pos += 2
            } else if (c == '$') {
                expansion(quoted = true)
            } else {
                word.append(c)
                pos++
            }
        }
        pos++
    }

    private fun escape() {
        startQuotedWord()
        if (pos + 1 < input.length) word.append(input[pos + 1])
        pos += 2
    }

    /** Handles $NAME and ${NAME}. Anything else starting with $ is just a dollar sign. */
    private fun expansion(quoted: Boolean) {
        val nameStart: Int
        val nameEnd: Int
        val next: Int
        if (pos + 1 < input.length && input[pos + 1] == '{') {
            nameStart = pos + 2
            nameEnd = input.indexOf('}', nameStart)
            next = nameEnd + 1
        } else {
            nameStart = pos + 1
            var end = nameStart
            while (end < input.length && isNameChar(input[end])) end++
            nameEnd = end
            next = end
        }

        if (nameEnd < 0 || !isValidName(input.substring(nameStart, nameEnd))) {
            if (!quoted) startWord()
            word.append('$')
            pos++
            return
        }

        val value = lookup(input.substring(nameStart, nameEnd))
        pos = next
        plain = false
        hasContent = true
        if (value == null) return // an unset name adds nothing, not even an empty word
        if (quoted) {
            word.append(value)
            return
        }
        // Unquoted values get split on whitespace, so `$a` with a="x y" passes two args.
        for (c in value) {
            if (c.isWhitespace()) {
                endWord()
            } else {
                startWord()
                word.append(c)
            }
        }
        plain = false
    }

    private fun pipe() {
        endWord()
        if (expectingTarget || !hasContent) throw ShellSyntaxError("|")
        endCommand()
        pos++
    }

    private fun ampersand() {
        endWord()
        // There's no && or mid-line &, so the only legal place is the very end.
        if (expectingTarget || !hasContent || input.substring(pos + 1).isNotBlank()) throw ShellSyntaxError("&")
        background = true
        pos = input.length
    }

    private fun redirection() {
        var fd = 1
        // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
        // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
        if (inWord && plain && (word.toString() == "1" || word.toString() == "2")) {
            fd = word[0] - '0'
            word.setLength(0)
            inWord = false
        }
        endWord()
        if (expectingTarget) throw ShellSyntaxError(">")

        val append = pos + 1 < input.length && input[pos + 1] == '>'
        pos += if (append) 2 else 1
        expectingTarget = true
        targetFd = fd
        targetAppend = append
        hasContent = true
    }

    private fun tilde() {
        val standsAlone = pos + 1 == input.length || input[pos + 1] == '/' || input[pos + 1].isWhitespace()
        val home = lookup("HOME")
        if (!inWord && standsAlone && home != null) {
            startQuotedWord()
            word.append(home)
        } else {
            startWord()
            word.append('~')
        }
        pos++
    }

    private fun startWord() {
        if (!inWord) {
            inWord = true
            plain = true
        }
        hasContent = true
    }

    private fun startQuotedWord() {
        startWord()
        plain = false
    }

    private fun endWord() {
        if (!inWord) return
        if (expectingTarget) {
            redirections.add(Redirection(targetFd, word.toString(), targetAppend))
            expectingTarget = false
        } else {
            argv.add(word.toString())
        }
        word.setLength(0)
        inWord = false
    }

    private fun endCommand() {
        commands.add(Command(argv, redirections))
        argv = mutableListOf()
        redirections = mutableListOf()
        hasContent = false
    }
}
