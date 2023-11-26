using System.Globalization;
using System.Text;

/// <summary>Runs a SELECT against one table, using an index when the WHERE clause allows it.</summary>
internal sealed class Query
{
    /// <summary>Thrown for mistakes in the query itself, like a table that doesn't exist.</summary>
    public sealed class QueryException(string message) : Exception(message);

    private readonly Database database;
    private readonly BTree btree;

    public Query(Database database)
    {
        this.database = database;
        btree = new BTree(database);
    }

    public void Run(Sql.Select select, TextWriter output)
    {
        List<Database.SchemaEntry> schema = database.Schema();
        Database.SchemaEntry table = schema.FirstOrDefault(entry =>
                entry.Type == "table" && entry.TableName.Equals(select.Table, StringComparison.OrdinalIgnoreCase))
            ?? throw new QueryException("no such table: " + select.Table);
        Sql.CreateTable definition = Sql.ParseCreateTable(table.Sql!);

        List<Sql.Expr> columns = ExpandStar(select.Columns, definition);
        foreach (Sql.Expr column in columns)
        {
            CheckColumns(column, definition);
        }
        if (select.Where != null)
        {
            CheckColumns(select.Where, definition);
        }

        // COUNT(*) on its own: no need to look at the rows themselves.
        bool counting = columns.Any(column => column is Sql.CountStar);
        if (counting && columns.Count > 1)
        {
            throw new QueryException("COUNT(*) can't be mixed with other columns here");
        }
        if (counting && select.Where == null)
        {
            output.Write(btree.CountRows(table.RootPage) + "\n");
            return;
        }

        long count = 0;
        long limit = select.Limit ?? long.MaxValue;
        var text = new StringBuilder();
        ForEachCandidate(schema, table, definition, select.Where, (rowid, payload) =>
        {
            if (count >= limit)
            {
                return;
            }
            var row = new Row(rowid, Records.Decode(payload, database.TextEncoding), definition);
            if (select.Where != null && !IsTrue(Evaluate(select.Where, row)))
            {
                return;
            }
            count++;
            if (!counting)
            {
                text.AppendJoin('|', columns.Select(column => Values.Format(Evaluate(column, row))));
                text.Append('\n');
            }
        });
        output.Write(counting ? count.ToString(CultureInfo.InvariantCulture) + "\n" : text.ToString());
    }

    /// <summary>
    /// Visits the rows that might match. With an index on a column the WHERE
    /// clause pins to one value, that's only the rows the index points at.
    /// Otherwise it's every row in the table.
    /// </summary>
    private void ForEachCandidate(List<Database.SchemaEntry> schema, Database.SchemaEntry table,
                                  Sql.CreateTable definition, Sql.Expr? where, BTree.RowVisitor visitor)
    {
        foreach (Database.SchemaEntry entry in schema)
        {
            if (entry.Type != "index" || entry.Sql == null
                || !entry.TableName.Equals(table.TableName, StringComparison.OrdinalIgnoreCase))
            {
                continue; // indexes without SQL are SQLite's own, for UNIQUE constraints
            }
            Sql.CreateIndex index;
            try
            {
                index = Sql.ParseCreateIndex(entry.Sql);
            }
            catch (ArgumentException)
            {
                continue; // an index on an expression, which the parser doesn't follow
            }
            // The index is sorted by its own collation. It only helps when that's
            // the one "column = literal" compares with, which is the column's.
            int column = Row.IndexOf(definition, index.Columns[0]);
            if (index.Partial || column < 0)
            {
                continue;
            }
            string collation = definition.Collations[column];
            if ((index.Collations[0] ?? collation) != collation || !Values.IsKnownCollation(collation))
            {
                continue;
            }
            object? key = EqualityKey(where, index.Columns[0], definition.Affinity(column));
            if (key == null)
            {
                continue;
            }
            var rowids = new List<long>();
            btree.SearchIndex(entry.RootPage, key, collation, index.Descending[0], rowids.Add);
            foreach (long rowid in rowids)
            {
                byte[]? payload = btree.FindRow(table.RootPage, rowid);
                if (payload != null)
                {
                    visitor(rowid, payload);
                }
            }
            return;
        }
        btree.ScanTable(table.RootPage, visitor);
    }

    /// <summary>
    /// If every matching row must have column = some literal, returns that literal,
    /// converted by the column's affinity the way the comparison would convert it.
    /// That holds for "column = literal" on its own, or as one side of an AND.
    /// </summary>
    private static object? EqualityKey(Sql.Expr? where, string column, string affinity)
    {
        if (where is not Sql.Binary(var op, var left, var right))
        {
            return null;
        }
        if (op == "AND")
        {
            return EqualityKey(left, column, affinity) ?? EqualityKey(right, column, affinity);
        }
        if (op != "=")
        {
            return null;
        }
        object? value = null;
        if (left is Sql.Column(var name) && name.Equals(column, StringComparison.OrdinalIgnoreCase)
            && right is Sql.Literal(var literal))
        {
            value = literal;
        }
        else if (right is Sql.Column(var otherName) && otherName.Equals(column, StringComparison.OrdinalIgnoreCase)
                 && left is Sql.Literal(var otherLiteral))
        {
            value = otherLiteral;
        }
        return Values.ApplyAffinity(value, ConversionFor(null, affinity));
    }

    private static List<Sql.Expr> ExpandStar(List<Sql.Expr> columns, Sql.CreateTable definition)
    {
        var expanded = new List<Sql.Expr>();
        foreach (Sql.Expr column in columns)
        {
            if (column is Sql.Star)
            {
                expanded.AddRange(definition.Columns.Select(name => new Sql.Column(name)));
            }
            else
            {
                expanded.Add(column);
            }
        }
        return expanded;
    }

    private static void CheckColumns(Sql.Expr expr, Sql.CreateTable definition)
    {
        switch (expr)
        {
            case Sql.Column(var name):
                if (Row.IndexOf(definition, name) < 0 && !IsRowidName(name))
                {
                    throw new QueryException("no such column: " + name);
                }
                break;
            case Sql.Binary(_, var left, var right):
                CheckColumns(left, definition);
                CheckColumns(right, definition);
                break;
        }
    }

    private static bool IsRowidName(string name)
    {
        return name.ToLowerInvariant() is "rowid" or "oid" or "_rowid_";
    }

    /// <summary>One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid.</summary>
    private sealed record Row(long Rowid, List<object?> Values, Sql.CreateTable Definition)
    {
        public static int IndexOf(Sql.CreateTable definition, string name)
        {
            return definition.Columns.FindIndex(column => column.Equals(name, StringComparison.OrdinalIgnoreCase));
        }

        public object? Get(string name)
        {
            int index = IndexOf(Definition, name);
            if (index < 0)
            {
                return Rowid; // CheckColumns already made sure this is rowid, oid or _rowid_
            }
            if (index == Definition.RowidAlias)
            {
                return Rowid;
            }
            // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
            object? value = index < Values.Count ? Values[index] : null;
            if (value is long whole && Definition.IsReal(index))
            {
                return (double)whole;
            }
            return value;
        }
    }

    /// <summary>Booleans come out as 1, 0 or null (unknown), as in SQL.</summary>
    private static object? Evaluate(Sql.Expr expr, Row row)
    {
        switch (expr)
        {
            case Sql.Column(var name):
                return row.Get(name);
            case Sql.Literal(var value):
                return value;
            case Sql.Binary("AND", var left, var right):
            {
                object? a = Evaluate(left, row);
                if (a != null && !IsTrue(a))
                {
                    return 0L;
                }
                object? b = Evaluate(right, row);
                if (b != null && !IsTrue(b))
                {
                    return 0L;
                }
                return a == null || b == null ? null : 1L;
            }
            case Sql.Binary("OR", var left, var right):
            {
                object? a = Evaluate(left, row);
                if (IsTrue(a))
                {
                    return 1L;
                }
                object? b = Evaluate(right, row);
                if (IsTrue(b))
                {
                    return 1L;
                }
                return a == null || b == null ? null : 0L;
            }
            case Sql.Binary(var op, var left, var right):
            {
                var (leftAffinity, leftCollation) = Traits(left, row.Definition);
                var (rightAffinity, rightCollation) = Traits(right, row.Definition);
                object? a = Values.ApplyAffinity(Evaluate(left, row), ConversionFor(leftAffinity, rightAffinity));
                object? b = Values.ApplyAffinity(Evaluate(right, row), ConversionFor(rightAffinity, leftAffinity));
                return Compare(op, a, b, leftCollation ?? rightCollation ?? "BINARY");
            }
            default:
                throw new InvalidOperationException("can't evaluate " + expr + " per row");
        }
    }

    /// <summary>
    /// The affinity and collation an operand brings to a comparison. Only
    /// columns have them: a literal, or anything worked out, has neither.
    /// </summary>
    private static (string? Affinity, string? Collation) Traits(Sql.Expr expr, Sql.CreateTable definition)
    {
        if (expr is not Sql.Column(var name))
        {
            return (null, null);
        }
        int index = Row.IndexOf(definition, name);
        return index < 0 ? ("INTEGER", "BINARY") : (definition.Affinity(index), definition.Collations[index]);
    }

    /// <summary>
    /// The affinity a comparison applies to one operand, given its own and the
    /// other's. Against a numeric operand, anything not numeric gets NUMERIC.
    /// Against TEXT, an operand with no affinity at all gets TEXT.
    /// </summary>
    private static string? ConversionFor(string? own, string? other)
    {
        static bool Numeric(string? affinity) => affinity is "INTEGER" or "REAL" or "NUMERIC";
        if (Numeric(other) && !Numeric(own))
        {
            return "NUMERIC";
        }
        return other == "TEXT" && own == null ? "TEXT" : null;
    }

    private static object? Compare(string op, object? a, object? b, string collation)
    {
        if (a == null || b == null)
        {
            return null; // anything compared with NULL is unknown
        }
        int comparison = Values.Compare(a, b, collation);
        bool result = op switch
        {
            "=" => comparison == 0,
            "!=" => comparison != 0,
            "<" => comparison < 0,
            "<=" => comparison <= 0,
            ">" => comparison > 0,
            ">=" => comparison >= 0,
            _ => throw new InvalidOperationException("unknown operator " + op),
        };
        return result ? 1L : 0L;
    }

    private static bool IsTrue(object? value)
    {
        return value switch
        {
            null => false,
            long whole => whole != 0,
            double real => real != 0,
            string text => double.TryParse(text.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out double number)
                           && number != 0,
            _ => false,
        };
    }
}
