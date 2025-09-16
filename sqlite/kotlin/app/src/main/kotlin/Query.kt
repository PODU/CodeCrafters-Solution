import Sql.Expr
import java.io.PrintStream

/** Runs a SELECT against one table, using an index when the WHERE clause allows it. */
class Query(private val database: Database) {
    /** Thrown for mistakes in the query itself, like a table that doesn't exist. */
    class QueryException(message: String) : Exception(message)

    private val btree = BTree(database)

    fun run(select: Sql.Select, out: PrintStream) {
        val schema = database.schema()
        val table = schema.firstOrNull { it.type == "table" && it.tableName.equals(select.table, ignoreCase = true) }
            ?: throw QueryException("no such table: ${select.table}")
        val definition = Sql.parseCreateTable(table.sql ?: throw QueryException("can't read table: ${select.table}"))

        val columns = expandStar(select.columns, definition)
        for (column in columns) {
            checkColumns(column, definition)
        }
        select.where?.let { checkColumns(it, definition) }

        // COUNT(*) on its own: no need to look at the rows themselves.
        val counting = columns.any { it is Expr.CountStar }
        if (counting && columns.size > 1) {
            throw QueryException("COUNT(*) can't be mixed with other columns here")
        }
        if (counting && select.where == null) {
            out.print("${btree.countRows(table.rootPage)}\n")
            return
        }

        var count = 0L
        val limit = select.limit ?: Long.MAX_VALUE
        val output = StringBuilder()
        forEachCandidate(schema, table, select.where) { rowid, payload ->
            if (count >= limit) {
                return@forEachCandidate
            }
            val row = Row(rowid, Records.decode(payload, database.textEncoding), definition)
            if (select.where != null && !isTrue(evaluate(select.where, row))) {
                return@forEachCandidate
            }
            count++
            if (!counting) {
                columns.joinTo(output, "|") { Values.format(evaluate(it, row)) }
                output.append('\n')
            }
        }
        out.print(if (counting) "$count\n" else output.toString())
    }

    /**
     * Visits the rows that might match. With an index on a column the WHERE
     * clause pins to one value, that's only the rows the index points at.
     * Otherwise it's every row in the table.
     */
    private fun forEachCandidate(
        schema: List<Database.SchemaEntry>,
        table: Database.SchemaEntry,
        where: Expr?,
        visitor: BTree.RowVisitor,
    ) {
        for (entry in schema) {
            if (entry.type != "index" || entry.sql == null || !entry.tableName.equals(table.tableName, ignoreCase = true)) {
                continue // indexes without SQL are SQLite's own, for UNIQUE constraints
            }
            val index = try {
                Sql.parseCreateIndex(entry.sql)
            } catch (e: IllegalArgumentException) {
                continue // an index on an expression, which the parser doesn't follow
            }
            val key = if (index.partial) null else equalityKey(where, index.columns.first())
            if (key == null) {
                continue
            }
            val rowids = mutableListOf<Long>()
            btree.searchIndex(entry.rootPage, key) { rowids.add(it) }
            for (rowid in rowids) {
                btree.findRow(table.rootPage, rowid)?.let { visitor.visit(rowid, it) }
            }
            return
        }
        btree.scanTable(table.rootPage, visitor)
    }

    /** One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid. */
    private class Row(val rowid: Long, val values: List<Any?>, val definition: Sql.CreateTable) {
        operator fun get(name: String): Any? {
            val index = indexOf(definition, name)
            if (index < 0) {
                return rowid // checkColumns already made sure this is rowid, oid or _rowid_
            }
            if (index == definition.rowidAlias) {
                return rowid
            }
            // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
            val value = values.getOrNull(index)
            if (value is Long && definition.isReal(index)) {
                return value.toDouble()
            }
            return value
        }

        companion object {
            fun indexOf(definition: Sql.CreateTable, name: String): Int =
                definition.columns.indexOfFirst { it.equals(name, ignoreCase = true) }
        }
    }

    companion object {
        /**
         * If every matching row must have column = some literal, returns that literal.
         * That holds for "column = literal" on its own, or as one side of an AND.
         */
        private fun equalityKey(where: Expr?, column: String): Any? {
            if (where !is Expr.Binary) {
                return null
            }
            if (where.operator == "AND") {
                return equalityKey(where.left, column) ?: equalityKey(where.right, column)
            }
            if (where.operator != "=") {
                return null
            }
            // Text keys only: the index stores numbers and text differently, and a
            // numeric literal against a text column would need type conversions.
            val (_, left, right) = where
            if (left is Expr.Column && left.name.equals(column, ignoreCase = true) &&
                right is Expr.Literal && right.value is String
            ) {
                return right.value
            }
            if (right is Expr.Column && right.name.equals(column, ignoreCase = true) &&
                left is Expr.Literal && left.value is String
            ) {
                return left.value
            }
            return null
        }

        private fun expandStar(columns: List<Expr>, definition: Sql.CreateTable): List<Expr> =
            columns.flatMap { column ->
                if (column is Expr.Star) definition.columns.map { Expr.Column(it) } else listOf(column)
            }

        private fun checkColumns(expr: Expr, definition: Sql.CreateTable) {
            when (expr) {
                is Expr.Column -> if (Row.indexOf(definition, expr.name) < 0 && !isRowidName(expr.name)) {
                    throw QueryException("no such column: ${expr.name}")
                }
                is Expr.Binary -> {
                    checkColumns(expr.left, definition)
                    checkColumns(expr.right, definition)
                }
                else -> {}
            }
        }

        private fun isRowidName(name: String): Boolean = name.lowercase() in listOf("rowid", "oid", "_rowid_")

        /** Booleans come out as 1, 0 or null (unknown), as in SQL. */
        private fun evaluate(expr: Expr, row: Row): Any? = when (expr) {
            is Expr.Column -> row[expr.name]
            is Expr.Literal -> expr.value
            is Expr.Binary -> when (expr.operator) {
                "AND" -> and(expr, row)
                "OR" -> or(expr, row)
                else -> compare(expr.operator, evaluate(expr.left, row), evaluate(expr.right, row))
            }
            else -> throw IllegalStateException("can't evaluate $expr per row")
        }

        private fun and(expr: Expr.Binary, row: Row): Any? {
            val a = evaluate(expr.left, row)
            if (a != null && !isTrue(a)) {
                return 0L
            }
            val b = evaluate(expr.right, row)
            if (b != null && !isTrue(b)) {
                return 0L
            }
            return if (a == null || b == null) null else 1L
        }

        private fun or(expr: Expr.Binary, row: Row): Any? {
            val a = evaluate(expr.left, row)
            if (isTrue(a)) {
                return 1L
            }
            val b = evaluate(expr.right, row)
            if (isTrue(b)) {
                return 1L
            }
            return if (a == null || b == null) null else 0L
        }

        private fun compare(operator: String, a: Any?, b: Any?): Any? {
            if (a == null || b == null) {
                return null // anything compared with NULL is unknown
            }
            val comparison = Values.compareLoosely(a, b)
            val result = when (operator) {
                "=" -> comparison == 0
                "!=" -> comparison != 0
                "<" -> comparison < 0
                "<=" -> comparison <= 0
                ">" -> comparison > 0
                ">=" -> comparison >= 0
                else -> throw IllegalStateException("unknown operator $operator")
            }
            return if (result) 1L else 0L
        }

        private fun isTrue(value: Any?): Boolean = when (value) {
            is Number -> value.toDouble() != 0.0
            is String -> value.trim(Character::isWhitespace).toDoubleOrNull()?.let { it != 0.0 } ?: false
            else -> false
        }
    }
}
