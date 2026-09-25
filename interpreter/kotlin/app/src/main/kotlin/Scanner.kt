/** Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end. */
class Scanner(private val source: String, private val reporter: Reporter) {
    private val tokens = ArrayList<Token>()
    private var start = 0
    private var current = 0
    private var line = 1

    fun scanTokens(): List<Token> {
        while (!isAtEnd()) {
            start = current
            scanToken()
        }
        tokens.add(Token(TokenType.EOF, "", null, line))
        return tokens
    }

    private fun scanToken() {
        when (val c = advance()) {
            '(' -> add(TokenType.LEFT_PAREN)
            ')' -> add(TokenType.RIGHT_PAREN)
            '{' -> add(TokenType.LEFT_BRACE)
            '}' -> add(TokenType.RIGHT_BRACE)
            ',' -> add(TokenType.COMMA)
            '.' -> add(TokenType.DOT)
            '-' -> add(TokenType.MINUS)
            '+' -> add(TokenType.PLUS)
            ';' -> add(TokenType.SEMICOLON)
            '*' -> add(TokenType.STAR)
            '!' -> add(if (match('=')) TokenType.BANG_EQUAL else TokenType.BANG)
            '=' -> add(if (match('=')) TokenType.EQUAL_EQUAL else TokenType.EQUAL)
            '<' -> add(if (match('=')) TokenType.LESS_EQUAL else TokenType.LESS)
            '>' -> add(if (match('=')) TokenType.GREATER_EQUAL else TokenType.GREATER)
            '/' -> if (match('/')) {
                while (peek() != '\n' && !isAtEnd()) advance() // a comment runs to the end of the line
            } else {
                add(TokenType.SLASH)
            }
            ' ', '\r', '\t' -> {}
            '\n' -> line++
            '"' -> string()
            else -> when {
                isDigit(c) -> number()
                isAlpha(c) -> identifier()
                else -> reporter.error(line, "Unexpected character: $c")
            }
        }
    }

    private fun string() {
        while (peek() != '"' && !isAtEnd()) {
            if (peek() == '\n') line++ // strings may span lines
            advance()
        }
        if (isAtEnd()) {
            reporter.error(line, "Unterminated string.")
            return
        }
        advance() // the closing quote
        add(TokenType.STRING, source.substring(start + 1, current - 1))
    }

    private fun number() {
        while (isDigit(peek())) advance()
        // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
        if (peek() == '.' && isDigit(peekNext())) {
            advance()
            while (isDigit(peek())) advance()
        }
        add(TokenType.NUMBER, source.substring(start, current).toDouble())
    }

    private fun identifier() {
        while (isAlpha(peek()) || isDigit(peek())) advance()
        add(KEYWORDS[source.substring(start, current)] ?: TokenType.IDENTIFIER)
    }

    private fun match(expected: Char): Boolean {
        if (isAtEnd() || source[current] != expected) return false
        current++
        return true
    }

    private fun peek(): Char = if (isAtEnd()) '\u0000' else source[current]

    private fun peekNext(): Char = if (current + 1 >= source.length) '\u0000' else source[current + 1]

    private fun advance(): Char = source[current++]

    private fun isAtEnd(): Boolean = current >= source.length

    private fun add(type: TokenType, literal: Any? = null) {
        tokens.add(Token(type, source.substring(start, current), literal, line))
    }

    companion object {
        private val KEYWORDS = mapOf(
            "and" to TokenType.AND, "class" to TokenType.CLASS, "else" to TokenType.ELSE,
            "false" to TokenType.FALSE, "for" to TokenType.FOR, "fun" to TokenType.FUN,
            "if" to TokenType.IF, "nil" to TokenType.NIL, "or" to TokenType.OR,
            "print" to TokenType.PRINT, "return" to TokenType.RETURN, "super" to TokenType.SUPER,
            "this" to TokenType.THIS, "true" to TokenType.TRUE, "var" to TokenType.VAR,
            "while" to TokenType.WHILE,
        )

        private fun isDigit(c: Char) = c in '0'..'9'

        private fun isAlpha(c: Char) = c in 'a'..'z' || c in 'A'..'Z' || c == '_'
    }
}
