import java.io.IOException;
import java.io.PrintStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.stream.Collectors;

/** Runs a SELECT against one table, using an index when the WHERE clause allows it. */
final class Query {
    /** Thrown for mistakes in the query itself, like a table that doesn't exist. */
    static final class QueryException extends Exception {
        QueryException(String message) {
            super(message);
        }
    }

    private final Database database;
    private final BTree btree;

    Query(Database database) {
        this.database = database;
        this.btree = new BTree(database);
    }

    void run(Sql.Select select, PrintStream out) throws IOException, QueryException {
        List<Database.SchemaEntry> schema = database.schema();
        Database.SchemaEntry table = schema.stream()
                .filter(entry -> entry.type().equals("table") && entry.tableName().equalsIgnoreCase(select.table()))
                .findFirst()
                .orElseThrow(() -> new QueryException("no such table: " + select.table()));
        Sql.CreateTable definition = Sql.parseCreateTable(table.sql());

        List<Sql.Expr> columns = expandStar(select.columns(), definition);
        for (Sql.Expr column : columns) {
            checkColumns(column, definition);
        }
        if (select.where() != null) {
            checkColumns(select.where(), definition);
        }

        // COUNT(*) on its own: no need to look at the rows themselves.
        boolean counting = columns.stream().anyMatch(column -> column instanceof Sql.Expr.CountStar);
        if (counting && columns.size() > 1) {
            throw new QueryException("COUNT(*) can't be mixed with other columns here");
        }
        if (counting && select.where() == null) {
            out.print(btree.countRows(table.rootPage()) + "\n");
            return;
        }

        long[] count = {0};
        long limit = select.limit() == null ? Long.MAX_VALUE : select.limit();
        StringBuilder output = new StringBuilder();
        forEachCandidate(schema, table, definition, select.where(), (rowid, payload) -> {
            if (count[0] >= limit) {
                return;
            }
            Row row = new Row(rowid, Records.decode(payload, database.textEncoding), definition);
            if (select.where() != null && !isTrue(evaluate(select.where(), row))) {
                return;
            }
            count[0]++;
            if (!counting) {
                output.append(columns.stream()
                        .map(column -> Values.format(evaluate(column, row)))
                        .collect(Collectors.joining("|")));
                output.append('\n');
            }
        });
        out.print(counting ? count[0] + "\n" : output);
    }

    /**
     * Visits the rows that might match. With an index on a column the WHERE
     * clause pins to one value, that's only the rows the index points at.
     * Otherwise it's every row in the table.
     */
    private void forEachCandidate(List<Database.SchemaEntry> schema, Database.SchemaEntry table,
                                  Sql.CreateTable definition, Sql.Expr where,
                                  BTree.RowVisitor visitor) throws IOException {
        for (Database.SchemaEntry entry : schema) {
            if (!entry.type().equals("index") || entry.sql() == null
                    || !entry.tableName().equalsIgnoreCase(table.tableName())) {
                continue; // indexes without SQL are SQLite's own, for UNIQUE constraints
            }
            Sql.CreateIndex index;
            try {
                index = Sql.parseCreateIndex(entry.sql());
            } catch (IllegalArgumentException e) {
                continue; // an index on an expression, which the parser doesn't follow
            }
            Object key = index.partial() ? null : equalityKey(where, index.columns().getFirst());
            if (key == null) {
                continue;
            }
            List<Long> rowids = new ArrayList<>();
            btree.searchIndex(entry.rootPage(), key, rowids::add);
            for (long rowid : rowids) {
                byte[] payload = btree.findRow(table.rootPage(), rowid);
                if (payload != null) {
                    visitor.visit(rowid, payload);
                }
            }
            return;
        }
        btree.scanTable(table.rootPage(), visitor);
    }

    /**
     * If every matching row must have column = some literal, returns that literal.
     * That holds for "column = literal" on its own, or as one side of an AND.
     */
    private static Object equalityKey(Sql.Expr where, String column) {
        if (!(where instanceof Sql.Expr.Binary(String operator, Sql.Expr left, Sql.Expr right))) {
            return null;
        }
        if (operator.equals("AND")) {
            Object key = equalityKey(left, column);
            return key != null ? key : equalityKey(right, column);
        }
        if (!operator.equals("=")) {
            return null;
        }
        // Text keys only: the index stores numbers and text differently, and a
        // numeric literal against a text column would need type conversions.
        if (left instanceof Sql.Expr.Column(String name) && name.equalsIgnoreCase(column)
                && right instanceof Sql.Expr.Literal(String value)) {
            return value;
        }
        if (right instanceof Sql.Expr.Column(String name) && name.equalsIgnoreCase(column)
                && left instanceof Sql.Expr.Literal(String value)) {
            return value;
        }
        return null;
    }

    private static List<Sql.Expr> expandStar(List<Sql.Expr> columns, Sql.CreateTable definition) {
        List<Sql.Expr> expanded = new ArrayList<>();
        for (Sql.Expr column : columns) {
            if (column instanceof Sql.Expr.Star) {
                definition.columns().forEach(name -> expanded.add(new Sql.Expr.Column(name)));
            } else {
                expanded.add(column);
            }
        }
        return expanded;
    }

    private static void checkColumns(Sql.Expr expr, Sql.CreateTable definition) throws QueryException {
        switch (expr) {
            case Sql.Expr.Column(String name) -> {
                if (Row.indexOf(definition, name) < 0 && !isRowidName(name)) {
                    throw new QueryException("no such column: " + name);
                }
            }
            case Sql.Expr.Binary(String operator, Sql.Expr left, Sql.Expr right) -> {
                checkColumns(left, definition);
                checkColumns(right, definition);
            }
            default -> { }
        }
    }

    private static boolean isRowidName(String name) {
        String lower = name.toLowerCase(Locale.ROOT);
        return lower.equals("rowid") || lower.equals("oid") || lower.equals("_rowid_");
    }

    /** One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid. */
    private record Row(long rowid, List<Object> values, Sql.CreateTable definition) {
        static int indexOf(Sql.CreateTable definition, String name) {
            for (int i = 0; i < definition.columns().size(); i++) {
                if (definition.columns().get(i).equalsIgnoreCase(name)) {
                    return i;
                }
            }
            return -1;
        }

        Object get(String name) {
            int index = indexOf(definition, name);
            if (index < 0) {
                return rowid; // checkColumns already made sure this is rowid, oid or _rowid_
            }
            if (index == definition.rowidAlias()) {
                return rowid;
            }
            // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
            Object value = index < values.size() ? values.get(index) : null;
            if (value instanceof Long whole && definition.isReal(index)) {
                return whole.doubleValue();
            }
            return value;
        }
    }

    /** Booleans come out as 1, 0 or null (unknown), as in SQL. */
    private static Object evaluate(Sql.Expr expr, Row row) {
        return switch (expr) {
            case Sql.Expr.Column(String name) -> row.get(name);
            case Sql.Expr.Literal(Object value) -> value;
            case Sql.Expr.Binary(String operator, Sql.Expr left, Sql.Expr right) -> switch (operator) {
                case "AND" -> {
                    Object a = evaluate(left, row);
                    if (a != null && !isTrue(a)) {
                        yield 0L;
                    }
                    Object b = evaluate(right, row);
                    if (b != null && !isTrue(b)) {
                        yield 0L;
                    }
                    yield a == null || b == null ? null : 1L;
                }
                case "OR" -> {
                    Object a = evaluate(left, row);
                    if (isTrue(a)) {
                        yield 1L;
                    }
                    Object b = evaluate(right, row);
                    if (isTrue(b)) {
                        yield 1L;
                    }
                    yield a == null || b == null ? null : 0L;
                }
                default -> compare(operator, evaluate(left, row), evaluate(right, row));
            };
            default -> throw new IllegalStateException("can't evaluate " + expr + " per row");
        };
    }

    private static Object compare(String operator, Object a, Object b) {
        if (a == null || b == null) {
            return null; // anything compared with NULL is unknown
        }
        int comparison = Values.compareLoosely(a, b);
        boolean result = switch (operator) {
            case "=" -> comparison == 0;
            case "!=" -> comparison != 0;
            case "<" -> comparison < 0;
            case "<=" -> comparison <= 0;
            case ">" -> comparison > 0;
            case ">=" -> comparison >= 0;
            default -> throw new IllegalStateException("unknown operator " + operator);
        };
        return result ? 1L : 0L;
    }

    private static boolean isTrue(Object value) {
        return switch (value) {
            case null -> false;
            case Number n -> n.doubleValue() != 0;
            case String s -> {
                try {
                    yield Double.parseDouble(s.strip()) != 0;
                } catch (NumberFormatException e) {
                    yield false;
                }
            }
            default -> false;
        };
    }
}
