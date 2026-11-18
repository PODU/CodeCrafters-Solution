# SQLite in Rust

My take on the [CodeCrafters "Build your own SQLite"](https://app.codecrafters.io/courses/sqlite/overview)
challenge. It's a port of my Java solution. It reads real SQLite database files
directly from disk, without any SQLite library. It can answer simple `SELECT`
queries, and uses an index when there's one that fits the query.

## Usage

You'll need Rust 1.96 (with Cargo).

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

It's the standard library throughout, with no crates.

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
| `database.rs` | Opens the file, reads the header, loads (and caches) pages, reads `sqlite_schema` |
| `page.rs` | One b-tree page: its header and cell pointers |
| `btree.rs` | Table scans, lookups by rowid, index searches, overflow pages (see below) |
| `records.rs` | Decodes the record format a row is stored in |
| `cursor.rs` | Big-endian integers and varints, bounds-checked so a corrupt file gives an error instead of a crash |
| `sql.rs` | Tokenizer and parser for `SELECT`, `CREATE TABLE` and `CREATE INDEX` |
| `query.rs` | Runs a `SELECT`: picks an index or a full scan, then filters and prints the rows |
| `values.rs` | Column values, SQLite's sort order and output formatting |
| `main.rs` | Reads the arguments, runs `.dbinfo`, `.tables` or a query, and reports errors |

**`btree.rs`:** a table is a b+tree keyed by rowid, so finding one row is a binary
search on each page on the way down. An index is a b-tree of
`(column values..., rowid)` entries. The entries sit in interior pages too, not
just in leaves. To find every entry with a given key, the search skips any
subtree whose keys are all too small or all too big. A `WITHOUT ROWID` table is
an index b-tree too, whose entries are whole rows: the primary key columns
first, then the other columns in table order.

**Overflow pages:** rows too big for their page continue on overflow pages. This
uses the formula from the file format docs for how much of the row stays on the
page.

**`query.rs`:** an index is used when the `WHERE` clause requires its first column
to equal a string, either alone or as one side of an `AND`. The whole `WHERE`
clause is still checked on every row the index returns. A column declared
`INTEGER PRIMARY KEY` isn't stored in the row at all, since it's the rowid, so
`query.rs` fills it in from the rowid. Likewise, SQLite stores a whole number in a
`REAL` column as an integer, so `query.rs` turns it back into `371.0`.

## Limits

- **Read-only:** it can't run `INSERT`, `UPDATE` or `CREATE`.
- **No joins:** queries read one table, with no `ORDER BY`, `GROUP BY`, or functions besides `COUNT(*)`.
- **Some tables can't be read:** that's views, and collations other than `BINARY`.
- **`WITHOUT ROWID` tables** are read with a full scan of their b-tree; neither their primary key nor their other indexes are used for lookups.
- **Some indexes aren't used:** that's indexes on numeric keys and indexes on expressions. Those queries fall back to a full table scan.
- **Text comparisons:** `WHERE` compares text that looks like a number as a number. That approximates SQLite's type affinity rules rather than following them exactly.
