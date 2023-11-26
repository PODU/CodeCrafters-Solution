using System.Globalization;

/// <summary>
/// A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
/// plus enough of CREATE TABLE and CREATE INDEX to read the schema.
/// </summary>
internal sealed class Sql
{
    public abstract record Expr;
    public sealed record Column(string Name) : Expr;
    public sealed record Literal(object? Value) : Expr;
    public sealed record Binary(string Operator, Expr Left, Expr Right) : Expr;
    public sealed record CountStar : Expr;
    public sealed record Star : Expr;

    public sealed record Select(List<Expr> Columns, string Table, Expr? Where, long? Limit);

    /// <summary>
    /// The columns of a table, in the order they're stored, with their declared
    /// types ("" if none). RowidAlias is the INTEGER PRIMARY KEY column, or -1.
    /// That column is stored as NULL, because its real value is the rowid.
    /// Collations are upper case, BINARY unless the column says otherwise.
    /// </summary>
    public sealed record CreateTable(string Name, List<string> Columns, List<string> Types, List<string> Collations,
                                     int RowidAlias)
    {
        /// <summary>
        /// SQLite stores a whole-number REAL as an integer to save space, and
        /// turns it back into a REAL when reading.
        /// </summary>
        public bool IsReal(int column)
        {
            return Affinity(column) == "REAL";
        }

        /// <summary>
        /// The affinity a column's declared type gives it, checked in this order:
        /// INT means INTEGER; CHAR, CLOB or TEXT means TEXT; BLOB or no type at
        /// all means BLOB; REAL, FLOA or DOUB means REAL; anything else NUMERIC.
        /// https://www.sqlite.org/datatype3.html#determination_of_column_affinity
        /// </summary>
        public string Affinity(int column)
        {
            string type = Types[column].ToUpperInvariant();
            if (type.Contains("INT"))
            {
                return "INTEGER";
            }
            if (type.Contains("CHAR") || type.Contains("CLOB") || type.Contains("TEXT"))
            {
                return "TEXT";
            }
            if (type.Contains("BLOB") || type == "")
            {
                return "BLOB";
            }
            if (type.Contains("REAL") || type.Contains("FLOA") || type.Contains("DOUB"))
            {
                return "REAL";
            }
            return "NUMERIC";
        }
    }

    /// <summary>
    /// Partial means the index has a WHERE clause of its own, so it only covers some rows.
    /// Collations holds each column's COLLATE, upper case, or null if it has none
    /// (it then uses the table column's). Descending is true for DESC columns.
    /// </summary>
    public sealed record CreateIndex(string Name, string Table, List<string> Columns, List<string?> Collations,
                                     List<bool> Descending, bool Partial);

    private enum Kind { Word, Quoted, String, Number, Symbol, End }

    /// <summary>Word is a keyword or a bare name, Quoted a name in "", `` or [] quotes.</summary>
    private sealed record Token(Kind Kind, string Text)
    {
        public bool Is(string keyword)
        {
            return (Kind == Kind.Word || Kind == Kind.Symbol) && Text.Equals(keyword, StringComparison.OrdinalIgnoreCase);
        }

        public bool IsName => Kind == Kind.Word || Kind == Kind.Quoted;
    }

    private static readonly string[] TwoCharSymbols = ["<=", ">=", "<>", "!=", "=="];

    private static List<Token> Tokenize(string sql)
    {
        var tokens = new List<Token>();
        int i = 0;
        while (i < sql.Length)
        {
            char c = sql[i];
            if (char.IsWhiteSpace(c))
            {
                i++;
            }
            else if (sql.AsSpan(i).StartsWith("--"))
            {
                int end = sql.IndexOf('\n', i);
                i = end < 0 ? sql.Length : end;
            }
            else if (c == '\'' || c == '"' || c == '`' || c == '[')
            {
                char close = c == '[' ? ']' : c;
                var text = new System.Text.StringBuilder();
                i++;
                while (true)
                {
                    if (i >= sql.Length)
                    {
                        throw new ArgumentException("unterminated " + c + " in: " + sql);
                    }
                    char d = sql[i++];
                    if (d == close)
                    {
                        // A doubled quote stands for one quote character.
                        if (close != ']' && i < sql.Length && sql[i] == close)
                        {
                            text.Append(close);
                            i++;
                            continue;
                        }
                        break;
                    }
                    text.Append(d);
                }
                tokens.Add(new Token(c == '\'' ? Kind.String : Kind.Quoted, text.ToString()));
            }
            else if (char.IsDigit(c) || (c == '.' && i + 1 < sql.Length && char.IsDigit(sql[i + 1])))
            {
                int start = i;
                while (i < sql.Length && (char.IsLetterOrDigit(sql[i]) || sql[i] == '.'))
                {
                    i++;
                }
                tokens.Add(new Token(Kind.Number, sql[start..i]));
            }
            else if (char.IsLetter(c) || c == '_')
            {
                int start = i;
                while (i < sql.Length && (char.IsLetterOrDigit(sql[i]) || sql[i] == '_' || sql[i] == '$'))
                {
                    i++;
                }
                tokens.Add(new Token(Kind.Word, sql[start..i]));
            }
            else
            {
                string two = i + 1 < sql.Length ? sql.Substring(i, 2) : "";
                if (TwoCharSymbols.Contains(two))
                {
                    tokens.Add(new Token(Kind.Symbol, two));
                    i += 2;
                }
                else
                {
                    tokens.Add(new Token(Kind.Symbol, c.ToString()));
                    i++;
                }
            }
        }
        tokens.Add(new Token(Kind.End, ""));
        return tokens;
    }

    private readonly List<Token> tokens;
    private int position;

    private Sql(string sql)
    {
        tokens = Tokenize(sql);
    }

    public static Select ParseSelect(string sql)
    {
        var parser = new Sql(sql);
        Select select = parser.ParseSelectStatement();
        parser.Finish();
        return select;
    }

    public static CreateTable ParseCreateTable(string sql)
    {
        return new Sql(sql).ParseCreateTableStatement();
    }

    public static CreateIndex ParseCreateIndex(string sql)
    {
        return new Sql(sql).ParseCreateIndexStatement();
    }

    private Select ParseSelectStatement()
    {
        Expect("SELECT");
        var columns = new List<Expr>();
        do
        {
            columns.Add(ResultColumn());
        } while (Accept(","));
        Expect("FROM");
        string table = Name();

        Expr? where = null;
        if (Accept("WHERE"))
        {
            where = Expression();
        }
        long? limit = null;
        if (Accept("LIMIT"))
        {
            limit = ParseLong(ExpectKind(Kind.Number).Text);
        }
        return new Select(columns, table, where, limit);
    }

    private Expr ResultColumn()
    {
        if (Accept("*"))
        {
            return new Star();
        }
        if (Peek().Is("COUNT") && tokens[position + 1].Is("("))
        {
            position += 2;
            Expect("*");
            Expect(")");
            return new CountStar();
        }
        Expr column = Expression();
        if (Accept("AS"))
        {
            Name(); // aliases don't show up in the output, so there's nothing to keep
        }
        return column;
    }

    // Precedence, loosest first: OR, AND, comparisons.

    private Expr Expression()
    {
        Expr left = And();
        while (Accept("OR"))
        {
            left = new Binary("OR", left, And());
        }
        return left;
    }

    private Expr And()
    {
        Expr left = Comparison();
        while (Accept("AND"))
        {
            left = new Binary("AND", left, Comparison());
        }
        return left;
    }

    private static readonly string[] ComparisonOperators = ["=", "==", "!=", "<>", "<=", ">=", "<", ">"];

    private Expr Comparison()
    {
        Expr left = Primary();
        foreach (string op in ComparisonOperators)
        {
            if (Accept(op))
            {
                string normalized = op switch
                {
                    "==" => "=",
                    "<>" => "!=",
                    _ => op,
                };
                return new Binary(normalized, left, Primary());
            }
        }
        return left;
    }

    private Expr Primary()
    {
        Token token = Peek();
        if (Accept("("))
        {
            Expr inner = Expression();
            Expect(")");
            return inner;
        }
        if (Accept("-"))
        {
            return new Literal(Negate(Number(ExpectKind(Kind.Number).Text)));
        }
        if (token.Kind == Kind.String)
        {
            position++;
            return new Literal(token.Text);
        }
        if (token.Kind == Kind.Number)
        {
            position++;
            return new Literal(Number(token.Text));
        }
        if (Accept("NULL"))
        {
            return new Literal(null);
        }
        string column = Name();
        if (Accept("."))
        {
            column = Name(); // table.column: there's only ever one table, so drop its name
        }
        return new Column(column);
    }

    private static object Number(string text)
    {
        if (long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out long whole))
        {
            return whole;
        }
        if (double.TryParse(text, NumberStyles.AllowDecimalPoint | NumberStyles.AllowExponent,
                CultureInfo.InvariantCulture, out double real))
        {
            return real;
        }
        throw new ArgumentException("For input string: \"" + text + "\"");
    }

    private static long ParseLong(string text)
    {
        if (long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out long value))
        {
            return value;
        }
        throw new ArgumentException("For input string: \"" + text + "\"");
    }

    private static object Negate(object number)
    {
        return number is long whole ? (object)-whole : (object)-(double)number;
    }

    /// <summary>
    /// CREATE TABLE name (column type constraints..., table constraints...)
    /// Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
    /// </summary>
    private CreateTable ParseCreateTableStatement()
    {
        Expect("CREATE");
        if (!Accept("TEMP"))
        {
            Accept("TEMPORARY");
        }
        Expect("TABLE");
        SkipIfNotExists();
        string name = QualifiedName();
        Expect("(");

        var columns = new List<string>();
        var types = new List<string>();
        var collations = new List<string>();
        int rowidAlias = -1;
        var integerColumns = new List<string>();
        do
        {
            List<Token> definition = DefinitionTokens();
            Token first = definition[0];
            if (first.Is("CONSTRAINT") || first.Is("PRIMARY") || first.Is("UNIQUE")
                || first.Is("CHECK") || first.Is("FOREIGN"))
            {
                // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                if (first.Is("PRIMARY") && definition.Count == 5 && integerColumns.Contains(definition[3].Text))
                {
                    rowidAlias = columns.IndexOf(definition[3].Text);
                }
                continue;
            }
            columns.Add(first.Text);
            types.Add(DeclaredType(definition));
            int collate = definition.FindIndex(token => token.Is("COLLATE"));
            collations.Add(collate > 0 && collate + 1 < definition.Count
                ? definition[collate + 1].Text.ToUpperInvariant()
                : "BINARY");
            bool integerType = definition.Count > 1 && definition[1].Is("INTEGER");
            if (integerType)
            {
                integerColumns.Add(first.Text);
            }
            for (int i = 1; i + 1 < definition.Count; i++)
            {
                if (integerType && definition[i].Is("PRIMARY") && definition[i + 1].Is("KEY")
                    && !(i + 2 < definition.Count && definition[i + 2].Is("DESC")))
                {
                    rowidAlias = columns.Count - 1;
                }
            }
        } while (Accept(","));
        return new CreateTable(name, columns, types, collations, rowidAlias);
    }

    private static readonly string[] ColumnConstraints =
    [
        "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
        "COLLATE", "REFERENCES", "GENERATED", "AS",
    ];

    /// <summary>The words after a column's name and before its first constraint, like "VARCHAR ( 20 )".</summary>
    private static string DeclaredType(List<Token> definition)
    {
        var words = new List<string>();
        foreach (Token token in definition.Skip(1))
        {
            if (ColumnConstraints.Any(token.Is))
            {
                break;
            }
            words.Add(token.Text);
        }
        return string.Join(" ", words);
    }

    /// <summary>The tokens of one column or constraint definition, up to the comma or bracket that ends it.</summary>
    private List<Token> DefinitionTokens()
    {
        var definition = new List<Token>();
        int depth = 0;
        while (true)
        {
            Token token = Peek();
            if (token.Kind == Kind.End)
            {
                throw new ArgumentException("CREATE TABLE ended early");
            }
            if (depth == 0 && (token.Is(",") || token.Is(")")))
            {
                if (definition.Count == 0)
                {
                    throw new ArgumentException("empty column definition");
                }
                return definition;
            }
            if (token.Is("("))
            {
                depth++;
            }
            else if (token.Is(")"))
            {
                depth--;
            }
            definition.Add(token);
            position++;
        }
    }

    /// <summary>CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)</summary>
    private CreateIndex ParseCreateIndexStatement()
    {
        Expect("CREATE");
        Accept("UNIQUE");
        Expect("INDEX");
        SkipIfNotExists();
        string name = QualifiedName();
        Expect("ON");
        string table = Name();
        Expect("(");
        var columns = new List<string>();
        var collations = new List<string?>();
        var descending = new List<bool>();
        do
        {
            columns.Add(Name());
            collations.Add(Accept("COLLATE") ? Name().ToUpperInvariant() : null);
            descending.Add(!Accept("ASC") && Accept("DESC"));
        } while (Accept(","));
        Expect(")");
        return new CreateIndex(name, table, columns, collations, descending, Accept("WHERE"));
    }

    private void SkipIfNotExists()
    {
        if (Accept("IF"))
        {
            Expect("NOT");
            Expect("EXISTS");
        }
    }

    /// <summary>A name, possibly with a schema in front of it, as in main.apples.</summary>
    private string QualifiedName()
    {
        string name = Name();
        if (Accept("."))
        {
            name = Name();
        }
        return name;
    }

    private Token Peek()
    {
        return tokens[position];
    }

    private bool Accept(string text)
    {
        if (Peek().Is(text))
        {
            position++;
            return true;
        }
        return false;
    }

    private void Expect(string text)
    {
        if (!Accept(text))
        {
            throw Error("expected " + text.ToUpperInvariant());
        }
    }

    private Token ExpectKind(Kind kind)
    {
        Token token = Peek();
        if (token.Kind != kind)
        {
            throw Error("expected a " + kind.ToString().ToLowerInvariant());
        }
        position++;
        return token;
    }

    private string Name()
    {
        Token token = Peek();
        if (!token.IsName && token.Kind != Kind.String)
        {
            throw Error("expected a name");
        }
        position++;
        return token.Text;
    }

    private void Finish()
    {
        Accept(";");
        if (Peek().Kind != Kind.End)
        {
            throw Error("unexpected text");
        }
    }

    private ArgumentException Error(string message)
    {
        Token token = Peek();
        string near = token.Kind == Kind.End ? "the end" : "\"" + token.Text + "\"";
        return new ArgumentException(message + " near " + near);
    }
}
