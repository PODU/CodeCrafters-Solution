/**
 * A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
 * plus enough of CREATE TABLE and CREATE INDEX to read the schema.
 */
class Sql private constructor(sql: String) {
    sealed interface Expr {
        data class Column(val name: String) : Expr
        data class Literal(val value: Any?) : Expr
        data class Binary(val operator: String, val left: Expr, val right: Expr) : Expr
        data object CountStar : Expr
        data object Star : Expr
    }

    data class Select(val columns: List<Expr>, val table: String, val where: Expr?, val limit: Long?)

    /**
     * The columns of a table, in the order they're stored, with their declared
     * types ("" if none). rowidAlias is the INTEGER PRIMARY KEY column, or -1.
     * That column is stored as NULL, because its real value is the rowid.
     */
    data class CreateTable(val name: String, val columns: List<String>, val types: List<String>, val rowidAlias: Int) {
        /**
         * SQLite stores a whole-number REAL as an integer to save space, and
         * turns it back into a REAL when reading. A column has REAL affinity
         * when its type mentions REAL, FLOA or DOUB, and not INT.
         * https://www.sqlite.org/datatype3.html#determination_of_column_affinity
         */
        fun isReal(column: Int): Boolean {
            val type = types[column].uppercase()
            if (listOf("INT", "CHAR", "CLOB", "TEXT", "BLOB").any { it in type }) {
                return false
            }
            return listOf("REAL", "FLOA", "DOUB").any { it in type }
        }
    }

    /** partial means the index has a WHERE clause of its own, so it only covers some rows. */
    data class CreateIndex(val name: String, val table: String, val columns: List<String>, val partial: Boolean)

    private enum class Kind { WORD, QUOTED, STRING, NUMBER, SYMBOL, END }

    /** WORD is a keyword or a bare name, QUOTED a name in "", `` or [] quotes. */
    private data class Token(val kind: Kind, val text: String) {
        fun isKeyword(keyword: String): Boolean =
            (kind == Kind.WORD || kind == Kind.SYMBOL) && text.equals(keyword, ignoreCase = true)

        val isName: Boolean
            get() = kind == Kind.WORD || kind == Kind.QUOTED
    }

    private val tokens = tokenize(sql)
    private var position = 0

    private fun select(): Select {
        expect("SELECT")
        val columns = mutableListOf<Expr>()
        do {
            columns.add(resultColumn())
        } while (accept(","))
        expect("FROM")
        val table = name()

        val where = if (accept("WHERE")) expression() else null
        val limit = if (accept("LIMIT")) expectKind(Kind.NUMBER).text.toLong() else null
        return Select(columns, table, where, limit)
    }

    private fun resultColumn(): Expr {
        if (accept("*")) {
            return Expr.Star
        }
        if (peek().isKeyword("COUNT") && tokens[position + 1].isKeyword("(")) {
            position += 2
            expect("*")
            expect(")")
            return Expr.CountStar
        }
        val column = expression()
        if (accept("AS")) {
            name() // aliases don't show up in the output, so there's nothing to keep
        }
        return column
    }

    // Precedence, loosest first: OR, AND, comparisons.
    private fun expression(): Expr {
        var left = and()
        while (accept("OR")) {
            left = Expr.Binary("OR", left, and())
        }
        return left
    }

    private fun and(): Expr {
        var left = comparison()
        while (accept("AND")) {
            left = Expr.Binary("AND", left, comparison())
        }
        return left
    }

    private fun comparison(): Expr {
        val left = primary()
        for (operator in listOf("=", "==", "!=", "<>", "<=", ">=", "<", ">")) {
            if (accept(operator)) {
                val normalized = when (operator) {
                    "==" -> "="
                    "<>" -> "!="
                    else -> operator
                }
                return Expr.Binary(normalized, left, primary())
            }
        }
        return left
    }

    private fun primary(): Expr {
        val token = peek()
        if (accept("(")) {
            val inner = expression()
            expect(")")
            return inner
        }
        if (accept("-")) {
            return Expr.Literal(negate(number(expectKind(Kind.NUMBER).text)))
        }
        if (token.kind == Kind.STRING) {
            position++
            return Expr.Literal(token.text)
        }
        if (token.kind == Kind.NUMBER) {
            position++
            return Expr.Literal(number(token.text))
        }
        if (accept("NULL")) {
            return Expr.Literal(null)
        }
        var column = name()
        if (accept(".")) {
            column = name() // table.column: there's only ever one table, so drop its name
        }
        return Expr.Column(column)
    }

    /**
     * CREATE TABLE name (column type constraints..., table constraints...)
     * Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
     */
    private fun createTable(): CreateTable {
        expect("CREATE")
        if (!accept("TEMP")) {
            accept("TEMPORARY")
        }
        expect("TABLE")
        skipIfNotExists()
        val name = qualifiedName()
        expect("(")

        val columns = mutableListOf<String>()
        val types = mutableListOf<String>()
        var rowidAlias = -1
        val integerColumns = mutableListOf<String>()
        do {
            val definition = definitionTokens()
            val first = definition.first()
            if (listOf("CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN").any { first.isKeyword(it) }) {
                // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                if (first.isKeyword("PRIMARY") && definition.size == 5 && definition[3].text in integerColumns) {
                    rowidAlias = columns.indexOf(definition[3].text)
                }
                continue
            }
            columns.add(first.text)
            types.add(declaredType(definition))
            val integerType = definition.size > 1 && definition[1].isKeyword("INTEGER")
            if (integerType) {
                integerColumns.add(first.text)
            }
            for (i in 1 until definition.size - 1) {
                if (integerType && definition[i].isKeyword("PRIMARY") && definition[i + 1].isKeyword("KEY") &&
                    !(i + 2 < definition.size && definition[i + 2].isKeyword("DESC"))
                ) {
                    rowidAlias = columns.size - 1
                }
            }
        } while (accept(","))
        return CreateTable(name, columns, types, rowidAlias)
    }

    /** The tokens of one column or constraint definition, up to the comma or bracket that ends it. */
    private fun definitionTokens(): List<Token> {
        val definition = mutableListOf<Token>()
        var depth = 0
        while (true) {
            val token = peek()
            if (token.kind == Kind.END) {
                throw IllegalArgumentException("CREATE TABLE ended early")
            }
            if (depth == 0 && (token.isKeyword(",") || token.isKeyword(")"))) {
                if (definition.isEmpty()) {
                    throw IllegalArgumentException("empty column definition")
                }
                return definition
            }
            if (token.isKeyword("(")) {
                depth++
            } else if (token.isKeyword(")")) {
                depth--
            }
            definition.add(token)
            position++
        }
    }

    /** CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...) */
    private fun createIndex(): CreateIndex {
        expect("CREATE")
        accept("UNIQUE")
        expect("INDEX")
        skipIfNotExists()
        val name = qualifiedName()
        expect("ON")
        val table = name()
        expect("(")
        val columns = mutableListOf<String>()
        do {
            columns.add(name())
            if (accept("COLLATE")) {
                name()
            }
            if (!accept("ASC")) {
                accept("DESC")
            }
        } while (accept(","))
        expect(")")
        return CreateIndex(name, table, columns, accept("WHERE"))
    }

    private fun skipIfNotExists() {
        if (accept("IF")) {
            expect("NOT")
            expect("EXISTS")
        }
    }

    /** A name, possibly with a schema in front of it, as in main.apples. */
    private fun qualifiedName(): String {
        var name = name()
        if (accept(".")) {
            name = name()
        }
        return name
    }

    private fun peek(): Token = tokens[position]

    private fun accept(text: String): Boolean {
        if (peek().isKeyword(text)) {
            position++
            return true
        }
        return false
    }

    private fun expect(text: String) {
        if (!accept(text)) {
            throw error("expected ${text.uppercase()}")
        }
    }

    private fun expectKind(kind: Kind): Token {
        val token = peek()
        if (token.kind != kind) {
            throw error("expected a ${kind.name.lowercase()}")
        }
        position++
        return token
    }

    private fun name(): String {
        val token = peek()
        if (!token.isName && token.kind != Kind.STRING) {
            throw error("expected a name")
        }
        position++
        return token.text
    }

    private fun finish() {
        accept(";")
        if (peek().kind != Kind.END) {
            throw error("unexpected text")
        }
    }

    private fun error(message: String): IllegalArgumentException {
        val token = peek()
        val near = if (token.kind == Kind.END) "the end" else "\"${token.text}\""
        return IllegalArgumentException("$message near $near")
    }

    companion object {
        fun parseSelect(sql: String): Select {
            val parser = Sql(sql)
            val select = parser.select()
            parser.finish()
            return select
        }

        fun parseCreateTable(sql: String): CreateTable = Sql(sql).createTable()

        fun parseCreateIndex(sql: String): CreateIndex = Sql(sql).createIndex()

        private val COLUMN_CONSTRAINTS = listOf(
            "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
            "COLLATE", "REFERENCES", "GENERATED", "AS",
        )

        private fun tokenize(sql: String): List<Token> {
            val tokens = mutableListOf<Token>()
            var i = 0
            while (i < sql.length) {
                val c = sql[i]
                if (Character.isWhitespace(c)) {
                    i++
                } else if (sql.startsWith("--", i)) {
                    val end = sql.indexOf('\n', i)
                    i = if (end < 0) sql.length else end
                } else if (c == '\'' || c == '"' || c == '`' || c == '[') {
                    val close = if (c == '[') ']' else c
                    val text = StringBuilder()
                    i++
                    while (true) {
                        if (i >= sql.length) {
                            throw IllegalArgumentException("unterminated $c in: $sql")
                        }
                        val d = sql[i++]
                        if (d == close) {
                            // A doubled quote stands for one quote character.
                            if (close != ']' && i < sql.length && sql[i] == close) {
                                text.append(close)
                                i++
                                continue
                            }
                            break
                        }
                        text.append(d)
                    }
                    tokens.add(Token(if (c == '\'') Kind.STRING else Kind.QUOTED, text.toString()))
                } else if (c.isDigit() || (c == '.' && i + 1 < sql.length && sql[i + 1].isDigit())) {
                    val start = i
                    while (i < sql.length && (sql[i].isLetterOrDigit() || sql[i] == '.')) {
                        i++
                    }
                    tokens.add(Token(Kind.NUMBER, sql.substring(start, i)))
                } else if (c.isLetter() || c == '_') {
                    val start = i
                    while (i < sql.length && (sql[i].isLetterOrDigit() || sql[i] == '_' || sql[i] == '$')) {
                        i++
                    }
                    tokens.add(Token(Kind.WORD, sql.substring(start, i)))
                } else {
                    val two = if (i + 1 < sql.length) sql.substring(i, i + 2) else ""
                    if (two in listOf("<=", ">=", "<>", "!=", "==")) {
                        tokens.add(Token(Kind.SYMBOL, two))
                        i += 2
                    } else {
                        tokens.add(Token(Kind.SYMBOL, c.toString()))
                        i++
                    }
                }
            }
            tokens.add(Token(Kind.END, ""))
            return tokens
        }

        /** The words after a column's name and before its first constraint, like "VARCHAR ( 20 )". */
        private fun declaredType(definition: List<Token>): String =
            definition.drop(1)
                .takeWhile { token -> COLUMN_CONSTRAINTS.none { token.isKeyword(it) } }
                .joinToString(" ") { it.text }

        private fun number(text: String): Any = text.toLongOrNull() ?: text.toDouble()

        private fun negate(number: Any): Any = if (number is Long) -number else -(number as Double)
    }
}
