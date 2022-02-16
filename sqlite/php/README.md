# SQLite in PHP

My take on the [CodeCrafters "Build your own SQLite"](https://app.codecrafters.io/courses/sqlite/overview)
challenge. It reads real SQLite database files directly from disk, without any
SQLite library (no PDO or `sqlite3` extension). It can answer simple `SELECT`
queries, and uses an index when there's one that fits the query. It's a port of
my Java solution.

## Usage

You'll need PHP 8.1 or newer. It needs no extensions beyond what every build has.

```sh
./your_program.sh sample.db .dbinfo
./your_program.sh sample.db .tables
./your_program.sh sample.db "SELECT COUNT(*) FROM apples"
./your_program.sh sample.db "SELECT name, color FROM apples WHERE color = 'Yellow'"
./your_program.sh companies.db "SELECT id, name FROM companies WHERE country = 'eritrea'"
```

`sample.db` is included. `./download_sample_databases.sh` fetches
`superheroes.db` (~1MB) and a small `companies.db` (~7MB). Both come from
[codecrafters-io/sample-sqlite-databases](https://github.com/codecrafters-io/sample-sqlite-databases).

## What the SQL can do

- `SELECT` a list of columns, `*` or `COUNT(*)`, `FROM` one table or view.
- The functions `length()`, `lower()`, `upper()` and `typeof()`.
- `WHERE` with `=`, `!=`, `<`, `<=`, `>`, `>=`, `IS [NOT]`, `IS [NOT] NULL`,
  `AND`, `OR` and parentheses, comparing columns with strings, numbers or `NULL`.
  Comparisons follow SQLite's type affinity rules.
- `LIMIT n`, which limits the rows printed.
- Keywords and names are case-insensitive, and names can be quoted.

The output looks like the `sqlite3` shell's: columns separated by `|`, with
`NULL` printed as nothing.

## How it fits together

| File | What it does |
| --- | --- |
| `app/main.php` | Reads the arguments, runs `.dbinfo`, `.tables` or a query, and prints any error |
| `app/Database.php` | Opens the file, reads the header, loads (and caches) pages, reads `sqlite_schema` |
| `app/Page.php` | One b-tree page: its header and cell pointers |
| `app/BTree.php` | Table scans, lookups by rowid, index searches, overflow pages (see below) |
| `app/Records.php` | Decodes the record format a row is stored in |
| `app/Cursor.php` | Big-endian integers and varints |
| `app/Sql.php` | Tokenizer and parser for `SELECT`, `CREATE TABLE` and `CREATE INDEX` |
| `app/Query.php` | Runs a `SELECT`: picks an index or a full scan, then filters and prints the rows |
| `app/Values.php` | SQLite's sort order and output formatting |

**`BTree`:** a table is a b+tree keyed by rowid, so finding one row is a binary
search on each page on the way down. An index is a b-tree of
`(column values..., rowid)` entries. The entries sit in interior pages too, not
just in leaves. To find every entry with a given key, the search skips any
subtree whose keys are all too small or all too big.

**Overflow pages:** rows too big for their page continue on overflow pages. This
uses the formula from the file format docs for how much of the row stays on the
page.

**`Query`:** an index is used when the `WHERE` clause requires its first column
to equal a literal (converted by the column's affinity), either alone or as one side of an `AND`. The whole `WHERE`
clause is still checked on every row the index returns. A column declared
`INTEGER PRIMARY KEY` isn't stored in the row at all, since it's the rowid, so
`Query` fills it in from the rowid. Likewise, SQLite stores a whole number in a
`REAL` column as an integer, so `Query` turns it back into `371.0`.

**Values in PHP:** text and blobs are both byte strings in PHP, so blobs are
wrapped in a small `Blob` class to keep SQLite's sort order (text before
blobs). Text is always kept as UTF-8, and UTF-16 databases are converted by
hand, so there's no need for `mbstring` or `iconv`. `REAL` values are printed
the way the `sqlite3` shell prints them, with up to 15 significant digits.

## Limits

- **Read-only:** it can't run `INSERT`, `UPDATE` or `CREATE`.
- **No joins:** queries read one table, with no `ORDER BY`, `GROUP BY`, or aggregates besides `COUNT(*)`.
- **Views:** only views whose columns are `*` or named columns (or aliased), without `LIMIT`.
- **Collations:** comparisons always use `BINARY`.
- **Some indexes aren't used:** that's indexes on expressions, partial indexes, `DESC` or non-`BINARY` indexes, and any index on a `WITHOUT ROWID` table. Those queries fall back to a full table scan.
