# SQLite in Clojure

My take on the [CodeCrafters "Build your own SQLite"](https://app.codecrafters.io/courses/sqlite/overview)
challenge. It's a port of my Java solution. It reads real SQLite database files
directly from disk (through Java interop), without any SQLite library. It can
answer simple `SELECT` queries, and uses an index when there's one that fits
the query.

## Usage

You'll need Clojure 1.12 (the `clj` CLI) and a JDK.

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

- `SELECT` a list of columns, `*` or `COUNT(*)`, `FROM` one table.
- `WHERE` with `=`, `!=`, `<`, `<=`, `>`, `>=`, `AND`, `OR` and parentheses,
  comparing columns with strings, numbers or `NULL`.
- `LIMIT n`.
- Keywords and names are case-insensitive, and names can be quoted.

The output looks like the `sqlite3` shell's: columns separated by `|`, with
`NULL` printed as nothing.

## How it fits together

| File | What it does |
| --- | --- |
| `core.clj` | Reads the command line and runs `.dbinfo`, `.tables` or a query |
| `database.clj` | Opens the file, reads the header, reads `sqlite_schema` |
| `page.clj` | Loads (and caches) pages, and reads a b-tree page's header and cell pointers |
| `btree.clj` | Table scans, lookups by rowid, index searches, overflow pages (see below) |
| `records.clj` | Decodes the record format a row is stored in |
| `cursor.clj` | Big-endian integers and varints |
| `sql.clj` | Tokenizer and parser for `SELECT`, `CREATE TABLE` and `CREATE INDEX` |
| `query.clj` | Runs a `SELECT`: picks an index or a full scan, then filters and prints the rows (see below) |
| `values.clj` | SQLite's sort order and output formatting |

Pages, rows, schema entries and parsed SQL are plain maps, and a table scan is
a lazy seq of `[rowid payload]` pairs, so a query is mostly `map`, `filter` and
`take` over the rows. Page loading lives in `page.clj` rather than
`database.clj` because reading `sqlite_schema` needs the b-tree code, and the
b-tree code needs pages. Clojure namespaces can't require each other in a loop.

**`btree.clj`:** a table is a b+tree keyed by rowid, so finding one row is a
binary search on each page on the way down. An index is a b-tree of
`(column values..., rowid)` entries. The entries sit in interior pages too, not
just in leaves. To find every entry with a given key, the search skips any
subtree whose keys are all too small or all too big.

**Overflow pages:** rows too big for their page continue on overflow pages. This
uses the formula from the file format docs for how much of the row stays on the
page.

**`query.clj`:** an index is used when the `WHERE` clause requires its first
column to equal a string, either alone or as one side of an `AND`. The whole
`WHERE` clause is still checked on every row the index returns. A column
declared `INTEGER PRIMARY KEY` isn't stored in the row at all, since it's the
rowid, so `query.clj` fills it in from the rowid. Likewise, SQLite stores a
whole number in a `REAL` column as an integer, so `query.clj` turns it back
into `371.0`.

## Limits

- **Read-only:** it can't run `INSERT`, `UPDATE` or `CREATE`.
- **No joins:** queries read one table, with no `ORDER BY`, `GROUP BY`, or functions besides `COUNT(*)`.
- **Some tables can't be read:** that's `WITHOUT ROWID` tables, views, and collations other than `BINARY`.
- **Some indexes aren't used:** that's indexes on numeric keys and indexes on expressions. Those queries fall back to a full table scan.
- **Text comparisons:** `WHERE` compares text that looks like a number as a number. That approximates SQLite's type affinity rules rather than following them exactly.
