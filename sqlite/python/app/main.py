import sys

from app import sql
from app.database import Database
from app.query import Query, QueryError


def main() -> None:
    if len(sys.argv) < 3:
        print("usage: ./your_program.sh <database path> <command>", file=sys.stderr)
        sys.exit(1)

    try:
        with Database(sys.argv[1]) as database:
            command = sys.argv[2].strip()
            match command:
                case ".dbinfo":
                    output = _dbinfo(database)
                case ".tables":
                    output = _tables(database)
                case _ if command.startswith("."):
                    raise QueryError(f"unknown command: {command}")
                case _:
                    output = Query(database).run(sql.parse_select(command))
    except (QueryError, ValueError, OSError) as e:
        print(f"Error: {e}", file=sys.stderr)
        sys.exit(1)

    # Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
    sys.stdout.buffer.write(output.encode("utf-8", "replace"))
    sys.stdout.buffer.flush()


def _dbinfo(database: Database) -> str:
    tables = sum(1 for entry in database.schema() if entry.type == "table")
    return f"database page size: {database.page_size}\nnumber of tables: {tables}\n"


def _tables(database: Database) -> str:
    """Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables."""
    names = sorted(
        entry.name for entry in database.schema() if entry.type == "table" and not entry.name.startswith("sqlite_")
    )
    return " ".join(names) + "\n"


if __name__ == "__main__":
    main()
