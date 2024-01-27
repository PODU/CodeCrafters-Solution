# SQLite in Elixir

My take on the [CodeCrafters "Build your own SQLite"](https://app.codecrafters.io/courses/sqlite/overview)
challenge. It's a port of my Java solution. It reads real SQLite database files
directly from disk with binary pattern matching, without any SQLite library. It
can answer simple `SELECT` queries, and uses an index when there's one that
fits the query.

## Usage

You'll need Elixir 1.18 or later (CodeCrafters runs 1.19).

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
| `lib/main.ex` | The escript entry point: runs `.dbinfo`, `.tables` or a query |
| `lib/database.ex` | Opens the file, reads the header, loads (and caches) pages, reads `sqlite_schema` |
| `lib/page.ex` | One b-tree page: its header and cell pointers |
| `lib/btree.ex` | Table scans, lookups by rowid, index searches, overflow pages (see below) |
| `lib/records.ex` | Decodes the record format a row is stored in |
| `lib/varint.ex` | Varints. Fixed-size big-endian integers are just binary patterns |
| `lib/sql.ex` | Tokenizer and parser for `SELECT`, `CREATE TABLE` and `CREATE INDEX` |
| `lib/query.ex` | Runs a `SELECT`: picks an index or a full scan, then filters and prints the rows |
| `lib/values.ex` | SQLite's sort order and output formatting |

**`Database`:** pages are read with `:file.pread` and kept in an ETS table, up
to the 256 most recently used. Lookups by rowid keep coming back to the same
few interior pages, so they rarely touch the disk twice.

**`BTree`:** a table is a b+tree keyed by rowid, so finding one row is a binary
search on each page on the way down. A full scan is a lazy `Stream`, so
`LIMIT` stops reading once it has enough rows. An index is a b-tree of
`(column values..., rowid)` entries. The entries sit in interior pages too, not
just in leaves. To find every entry with a given key, the search skips any
subtree whose keys are all too small or all too big.

**Overflow pages:** rows too big for their page continue on overflow pages. This
uses the formula from the file format docs for how much of the row stays on the
page.

**`Query`:** an index is used when the `WHERE` clause requires its first column
to equal a string, either alone or as one side of an `AND`. The whole `WHERE`
clause is still checked on every row the index returns. A column declared
`INTEGER PRIMARY KEY` isn't stored in the row at all, since it's the rowid, so
`Query` fills it in from the rowid. Likewise, SQLite stores a whole number in a
`REAL` column as an integer, so `Query` turns it back into `371.0`.

## Limits

- **Read-only:** it can't run `INSERT`, `UPDATE` or `CREATE`.
- **No joins:** queries read one table, with no `ORDER BY`, `GROUP BY`, or functions besides `COUNT(*)`.
- **Some tables can't be read:** that's `WITHOUT ROWID` tables, views, and collations other than `BINARY`.
- **Some indexes aren't used:** that's indexes on numeric keys and indexes on expressions. Those queries fall back to a full table scan.
- **Text comparisons:** `WHERE` compares text that looks like a number as a number. That approximates SQLite's type affinity rules rather than following them exactly.
