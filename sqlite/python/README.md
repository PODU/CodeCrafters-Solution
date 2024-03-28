# SQLite in Python

My take on the [CodeCrafters "Build your own SQLite"](https://app.codecrafters.io/courses/sqlite/overview)
challenge. It reads real SQLite database files directly from disk, without any
SQLite library (not even Python's built-in `sqlite3`). It can answer simple
`SELECT` queries, and uses an index when there's one that fits the query. It's a
port of my Java solution, and behaves the same way.

## Usage

You'll need Python 3.14 and [uv](https://docs.astral.sh/uv/). There are no
dependencies outside the standard library.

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
| `app/database.py` | Opens the file, reads the header, loads (and caches) pages, reads `sqlite_schema` |
| `app/page.py` | One b-tree page: its header and cell pointers |
| `app/btree.py` | Table scans, lookups by rowid, index searches, overflow pages (see below) |
| `app/records.py` | Decodes the record format a row is stored in |
| `app/cursor.py` | Big-endian integers and varints |
| `app/sql.py` | Tokenizer and parser for `SELECT`, `CREATE TABLE` and `CREATE INDEX` |
| `app/query.py` | Runs a `SELECT`: picks an index or a full scan, then filters and prints the rows |
| `app/values.py` | SQLite's sort order and output formatting |
| `app/main.py` | Reads the arguments and runs `.dbinfo`, `.tables` or the query |

**`btree.py`:** a table is a b+tree keyed by rowid, so finding one row is a binary
search on each page on the way down. An index is a b-tree of
`(column values..., rowid)` entries. The entries sit in interior pages too, not
just in leaves. To find every entry with a given key, the search skips any
subtree whose keys are all too small or all too big. Scans and searches are
generators, so a query with a `LIMIT` stops reading once it has enough rows.

**Overflow pages:** rows too big for their page continue on overflow pages. This
uses the formula from the file format docs for how much of the row stays on the
page.

**`query.py`:** an index is used when the `WHERE` clause requires its first column
to equal a string, either alone or as one side of an `AND`. The whole `WHERE`
clause is still checked on every row the index returns. A column declared
`INTEGER PRIMARY KEY` isn't stored in the row at all, since it's the rowid, so
`query.py` fills it in from the rowid. Likewise, SQLite stores a whole number in a
`REAL` column as an integer, so `query.py` turns it back into `371.0`.

**`values.py`:** other `REAL`s are printed the way the Java version prints them,
e.g. `1.0E+20` and `0.000010`, so the two give the same output byte for byte.
The `sqlite3` shell would print `1.0e+20` and `1.0e-05`.

## Limits

- **Read-only:** it can't run `INSERT`, `UPDATE` or `CREATE`.
- **No joins:** queries read one table, with no `ORDER BY`, `GROUP BY`, or functions besides `COUNT(*)`.
- **Some tables can't be read:** that's `WITHOUT ROWID` tables, views, and collations other than `BINARY`.
- **Some indexes aren't used:** that's indexes on numeric keys and indexes on expressions. Those queries fall back to a full table scan.
- **Text comparisons:** `WHERE` compares text that looks like a number as a number. That approximates SQLite's type affinity rules rather than following them exactly.
