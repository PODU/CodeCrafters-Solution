import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
 * plus enough of CREATE TABLE and CREATE INDEX to read the schema.
 */
final class Sql {
    sealed interface Expr {
        record Column(String name) implements Expr { }
        record Literal(Object value) implements Expr { }
        record Binary(String operator, Expr left, Expr right) implements Expr { }
        record CountStar() implements Expr { }
        record Star() implements Expr { }
    }

    record Select(List<Expr> columns, String table, Expr where, Long limit) { }

    /**
     * The columns of a table, in the order they're stored, with their declared
     * types ("" if none). rowidAlias is the INTEGER PRIMARY KEY column, or -1.
     * That column is stored as NULL, because its real value is the rowid.
     */
    record CreateTable(String name, List<String> columns, List<String> types, int rowidAlias) {
        /**
         * SQLite stores a whole-number REAL as an integer to save space, and
         * turns it back into a REAL when reading. A column has REAL affinity
         * when its type mentions REAL, FLOA or DOUB, and not INT.
         * https://www.sqlite.org/datatype3.html#determination_of_column_affinity
         */
        boolean isReal(int column) {
            String type = types.get(column).toUpperCase(Locale.ROOT);
            if (type.contains("INT") || type.contains("CHAR") || type.contains("CLOB")
                    || type.contains("TEXT") || type.contains("BLOB")) {
                return false;
            }
            return type.contains("REAL") || type.contains("FLOA") || type.contains("DOUB");
        }
    }

    /** partial means the index has a WHERE clause of its own, so it only covers some rows. */
    record CreateIndex(String name, String table, List<String> columns, boolean partial) { }

    private enum Kind { WORD, QUOTED, STRING, NUMBER, SYMBOL, END }

    /** WORD is a keyword or a bare name, QUOTED a name in "", `` or [] quotes. */
    private record Token(Kind kind, String text) {
        boolean is(String keyword) {
            return (kind == Kind.WORD || kind == Kind.SYMBOL) && text.equalsIgnoreCase(keyword);
        }

        boolean isName() {
            return kind == Kind.WORD || kind == Kind.QUOTED;
        }
    }

    private static List<Token> tokenize(String sql) {
        List<Token> tokens = new ArrayList<>();
        int i = 0;
        while (i < sql.length()) {
            char c = sql.charAt(i);
            if (Character.isWhitespace(c)) {
                i++;
            } else if (sql.startsWith("--", i)) {
                int end = sql.indexOf('\n', i);
                i = end < 0 ? sql.length() : end;
            } else if (c == '\'' || c == '"' || c == '`' || c == '[') {
                char close = c == '[' ? ']' : c;
                StringBuilder text = new StringBuilder();
                i++;
                while (true) {
                    if (i >= sql.length()) {
                        throw new IllegalArgumentException("unterminated " + c + " in: " + sql);
                    }
                    char d = sql.charAt(i++);
                    if (d == close) {
                        // A doubled quote stands for one quote character.
                        if (close != ']' && i < sql.length() && sql.charAt(i) == close) {
                            text.append(close);
                            i++;
                            continue;
                        }
                        break;
                    }
                    text.append(d);
                }
                tokens.add(new Token(c == '\'' ? Kind.STRING : Kind.QUOTED, text.toString()));
            } else if (Character.isDigit(c) || (c == '.' && i + 1 < sql.length() && Character.isDigit(sql.charAt(i + 1)))) {
                int start = i;
                while (i < sql.length() && (Character.isLetterOrDigit(sql.charAt(i)) || sql.charAt(i) == '.')) {
                    i++;
                }
                tokens.add(new Token(Kind.NUMBER, sql.substring(start, i)));
            } else if (Character.isLetter(c) || c == '_') {
                int start = i;
                while (i < sql.length() && (Character.isLetterOrDigit(sql.charAt(i)) || sql.charAt(i) == '_' || sql.charAt(i) == '$')) {
                    i++;
                }
                tokens.add(new Token(Kind.WORD, sql.substring(start, i)));
            } else {
                String two = i + 1 < sql.length() ? sql.substring(i, i + 2) : "";
                if (List.of("<=", ">=", "<>", "!=", "==").contains(two)) {
                    tokens.add(new Token(Kind.SYMBOL, two));
                    i += 2;
                } else {
                    tokens.add(new Token(Kind.SYMBOL, String.valueOf(c)));
                    i++;
                }
            }
        }
        tokens.add(new Token(Kind.END, ""));
        return tokens;
    }

    private final List<Token> tokens;
    private int position;

    private Sql(String sql) {
        this.tokens = tokenize(sql);
    }

    static Select parseSelect(String sql) {
        Sql parser = new Sql(sql);
        Select select = parser.select();
        parser.finish();
        return select;
    }

    static CreateTable parseCreateTable(String sql) {
        return new Sql(sql).createTable();
    }

    static CreateIndex parseCreateIndex(String sql) {
        return new Sql(sql).createIndex();
    }

    private Select select() {
        expect("SELECT");
        List<Expr> columns = new ArrayList<>();
        do {
            columns.add(resultColumn());
        } while (accept(","));
        expect("FROM");
        String table = name();

        Expr where = null;
        if (accept("WHERE")) {
            where = expression();
        }
        Long limit = null;
        if (accept("LIMIT")) {
            limit = Long.parseLong(expectKind(Kind.NUMBER).text());
        }
        return new Select(columns, table, where, limit);
    }

    private Expr resultColumn() {
        if (accept("*")) {
            return new Expr.Star();
        }
        if (peek().is("COUNT") && tokens.get(position + 1).is("(")) {
            position += 2;
            expect("*");
            expect(")");
            return new Expr.CountStar();
        }
        Expr column = expression();
        if (accept("AS")) {
            name(); // aliases don't show up in the output, so there's nothing to keep
        }
        return column;
    }

    // Precedence, loosest first: OR, AND, comparisons.

    private Expr expression() {
        Expr left = and();
        while (accept("OR")) {
            left = new Expr.Binary("OR", left, and());
        }
        return left;
    }

    private Expr and() {
        Expr left = comparison();
        while (accept("AND")) {
            left = new Expr.Binary("AND", left, comparison());
        }
        return left;
    }

    private Expr comparison() {
        Expr left = primary();
        for (String operator : List.of("=", "==", "!=", "<>", "<=", ">=", "<", ">")) {
            if (accept(operator)) {
                String normalized = switch (operator) {
                    case "==" -> "=";
                    case "<>" -> "!=";
                    default -> operator;
                };
                return new Expr.Binary(normalized, left, primary());
            }
        }
        return left;
    }

    private Expr primary() {
        Token token = peek();
        if (accept("(")) {
            Expr inner = expression();
            expect(")");
            return inner;
        }
        if (accept("-")) {
            return new Expr.Literal(negate(number(expectKind(Kind.NUMBER).text())));
        }
        if (token.kind() == Kind.STRING) {
            position++;
            return new Expr.Literal(token.text());
        }
        if (token.kind() == Kind.NUMBER) {
            position++;
            return new Expr.Literal(number(token.text()));
        }
        if (accept("NULL")) {
            return new Expr.Literal(null);
        }
        String column = name();
        if (accept(".")) {
            column = name(); // table.column: there's only ever one table, so drop its name
        }
        return new Expr.Column(column);
    }

    private static Object number(String text) {
        try {
            return Long.parseLong(text);
        } catch (NumberFormatException notAnInteger) {
            return Double.parseDouble(text);
        }
    }

    private static Object negate(Object number) {
        return number instanceof Long l ? (Object) (-l) : (Object) (-(Double) number);
    }

    /**
     * CREATE TABLE name (column type constraints..., table constraints...)
     * Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
     */
    private CreateTable createTable() {
        expect("CREATE");
        if (!accept("TEMP")) {
            accept("TEMPORARY");
        }
        expect("TABLE");
        skipIfNotExists();
        String name = qualifiedName();
        expect("(");

        List<String> columns = new ArrayList<>();
        List<String> types = new ArrayList<>();
        int rowidAlias = -1;
        List<String> integerColumns = new ArrayList<>();
        do {
            List<Token> definition = definitionTokens();
            Token first = definition.getFirst();
            if (first.is("CONSTRAINT") || first.is("PRIMARY") || first.is("UNIQUE")
                    || first.is("CHECK") || first.is("FOREIGN")) {
                // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                if (first.is("PRIMARY") && definition.size() == 5 && integerColumns.contains(definition.get(3).text())) {
                    rowidAlias = columns.indexOf(definition.get(3).text());
                }
                continue;
            }
            columns.add(first.text());
            types.add(declaredType(definition));
            boolean integerType = definition.size() > 1 && definition.get(1).is("INTEGER");
            if (integerType) {
                integerColumns.add(first.text());
            }
            for (int i = 1; i + 1 < definition.size(); i++) {
                if (integerType && definition.get(i).is("PRIMARY") && definition.get(i + 1).is("KEY")
                        && !(i + 2 < definition.size() && definition.get(i + 2).is("DESC"))) {
                    rowidAlias = columns.size() - 1;
                }
            }
        } while (accept(","));
        return new CreateTable(name, columns, types, rowidAlias);
    }

    private static final List<String> COLUMN_CONSTRAINTS = List.of(
            "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
            "COLLATE", "REFERENCES", "GENERATED", "AS");

    /** The words after a column's name and before its first constraint, like "VARCHAR ( 20 )". */
    private static String declaredType(List<Token> definition) {
        StringBuilder type = new StringBuilder();
        for (Token token : definition.subList(1, definition.size())) {
            if (COLUMN_CONSTRAINTS.stream().anyMatch(token::is)) {
                break;
            }
            type.append(type.isEmpty() ? "" : " ").append(token.text());
        }
        return type.toString();
    }

    /** The tokens of one column or constraint definition, up to the comma or bracket that ends it. */
    private List<Token> definitionTokens() {
        List<Token> definition = new ArrayList<>();
        int depth = 0;
        while (true) {
            Token token = peek();
            if (token.kind() == Kind.END) {
                throw new IllegalArgumentException("CREATE TABLE ended early");
            }
            if (depth == 0 && (token.is(",") || token.is(")"))) {
                if (definition.isEmpty()) {
                    throw new IllegalArgumentException("empty column definition");
                }
                return definition;
            }
            if (token.is("(")) {
                depth++;
            } else if (token.is(")")) {
                depth--;
            }
            definition.add(token);
            position++;
        }
    }

    /** CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...) */
    private CreateIndex createIndex() {
        expect("CREATE");
        accept("UNIQUE");
        expect("INDEX");
        skipIfNotExists();
        String name = qualifiedName();
        expect("ON");
        String table = name();
        expect("(");
        List<String> columns = new ArrayList<>();
        do {
            columns.add(name());
            if (accept("COLLATE")) {
                name();
            }
            if (!accept("ASC")) {
                accept("DESC");
            }
        } while (accept(","));
        expect(")");
        return new CreateIndex(name, table, columns, accept("WHERE"));
    }

    private void skipIfNotExists() {
        if (accept("IF")) {
            expect("NOT");
            expect("EXISTS");
        }
    }

    /** A name, possibly with a schema in front of it, as in main.apples. */
    private String qualifiedName() {
        String name = name();
        if (accept(".")) {
            name = name();
        }
        return name;
    }

    private Token peek() {
        return tokens.get(position);
    }

    private boolean accept(String text) {
        if (peek().is(text)) {
            position++;
            return true;
        }
        return false;
    }

    private void expect(String text) {
        if (!accept(text)) {
            throw error("expected " + text.toUpperCase(Locale.ROOT));
        }
    }

    private Token expectKind(Kind kind) {
        Token token = peek();
        if (token.kind() != kind) {
            throw error("expected a " + kind.name().toLowerCase(Locale.ROOT));
        }
        position++;
        return token;
    }

    private String name() {
        Token token = peek();
        if (!token.isName() && token.kind() != Kind.STRING) {
            throw error("expected a name");
        }
        position++;
        return token.text();
    }

    private void finish() {
        accept(";");
        if (peek().kind() != Kind.END) {
            throw error("unexpected text");
        }
    }

    private IllegalArgumentException error(String message) {
        Token token = peek();
        String near = token.kind() == Kind.END ? "the end" : "\"" + token.text() + "\"";
        return new IllegalArgumentException(message + " near " + near);
    }
}
